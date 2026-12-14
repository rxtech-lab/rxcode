import Darwin
import Foundation
import RxAgentProcess

nonisolated struct InspectorProcess: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let pid: pid_t
        let start: UInt64
    }

    struct Owner: Sendable {
        let session: String?
        let title: String
        let source: String
    }

    let id: ID
    let parent: pid_t
    let path: String
    let owner: Owner
    let memory: UInt64
    let cpu: Double?
    let watts: Double?
    let started: Date

    var name: String { URL(fileURLWithPath: path).lastPathComponent }
    var memoryText: String { ByteCountFormatter.string(fromByteCount: Int64(clamping: memory), countStyle: .memory) }
    var cpuText: String { cpu.map { String(format: "%.1f%%", $0) } ?? "—" }
    var powerText: String {
        guard let watts else { return "—" }
        return watts < 1 ? String(format: "%.0f mW", watts * 1000) : String(format: "%.2f W", watts)
    }
}

/// Each visible inspector owns its previous counters. No timer runs for closed tabs.
actor InspectorProcessMonitor {
    private struct Counters {
        let time: TimeInterval
        let cpu: UInt64
        let energy: UInt64
    }
    private let nanosPerTick: Double = {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        return Double(scale.numer) / Double(scale.denom)
    }()
    private var previous: [InspectorProcess.ID: Counters] = [:]

    private func info(_ pid: pid_t) -> proc_bsdinfo? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size,
              bsd.pbi_uid == geteuid(), bsd.pbi_status != SZOMB else { return nil }
        return bsd
    }

    private func usage(_ pid: pid_t) -> rusage_info_v6? {
        var value = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &value) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        return status == 0 ? value : nil
    }

    private func executable(_ pid: pid_t) -> String? {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &bytes, UInt32(bytes.count))
        guard length > 0 else { return nil }
        return String(decoding: bytes.prefix(Int(length)), as: UTF8.self)
    }

    /// One kernel snapshot instead of spawning ps or probing every PID on the Mac.
    private func children() -> [pid_t: [pid_t]] {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(geteuid())]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return [:] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = list.count * stride
        let status = list.withUnsafeMutableBytes { sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }
        guard status == 0 else { return [:] }
        var result: [pid_t: [pid_t]] = [:]
        for item in list.prefix(size / stride) {
            result[item.kp_eproc.e_ppid, default: []].append(item.kp_proc.p_pid)
        }
        return result
    }

    func sample(owners: [pid_t: InspectorProcess.Owner]) -> [InspectorProcess] {
        let tree = children()
        let global = InspectorProcess.Owner(session: nil, title: "RxCode", source: "App helper")
        var stack = [(getpid(), global)]
        var rows = [InspectorProcess]()
        var next = [InspectorProcess.ID: Counters]()
        while let (parent, inherited) = stack.popLast() {
            for pid in tree[parent] ?? [] {
                guard !AgentProcessLifetime.isWatcher(pid),
                      !ProcessLifetimeWatcher.isWatcher(pid),
                      let bsd = info(pid), bsd.pbi_ppid == parent else { continue }
                let owner = owners[pid] ?? inherited
                stack.append((pid, owner))
                guard let raw = usage(pid), let path = executable(pid) else { continue }
                let id = InspectorProcess.ID(pid: pid, start: raw.ri_proc_start_abstime)
                let now = Counters(time: ProcessInfo.processInfo.systemUptime,
                                   cpu: raw.ri_user_time + raw.ri_system_time, energy: raw.ri_energy_nj)
                next[id] = now
                var cpu: Double?
                var watts: Double?
                if let old = previous[id], now.time > old.time {
                    let interval = (now.time - old.time) * 1e9
                    if now.cpu >= old.cpu { cpu = Double(now.cpu - old.cpu) * nanosPerTick * 100 / interval }
                    if now.energy > 0, now.energy >= old.energy {
                        watts = Double(now.energy - old.energy) / interval
                    }
                }
                rows.append(InspectorProcess(id: id, parent: parent, path: path, owner: owner,
                    memory: raw.ri_phys_footprint, cpu: cpu, watts: watts,
                    started: Date(timeIntervalSince1970: Double(bsd.pbi_start_tvsec))))
            }
        }
        previous = next
        return rows.sorted { $0.memory == $1.memory ? $0.id.pid < $1.id.pid : $0.memory > $1.memory }
    }

    func terminate(_ row: InspectorProcess) throws {
        let pid = row.id.pid
        guard pid > 1, pid != getpid(), !AgentProcessLifetime.isWatcher(pid),
              !ProcessLifetimeWatcher.isWatcher(pid),
              let target = info(pid), target.pbi_ppid == row.parent else { throw POSIXError(.ESRCH) }
        var ancestor = row.parent
        var seen = Set<pid_t>()
        while ancestor != getpid() {
            guard seen.insert(ancestor).inserted, let parent = info(ancestor) else { throw POSIXError(.ECHILD) }
            ancestor = pid_t(parent.pbi_ppid)
        }
        guard executable(pid) == row.path, usage(pid)?.ri_proc_start_abstime == row.id.start else {
            throw POSIXError(.ESRCH)
        }
        guard kill(pid, SIGTERM) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
    }
}
