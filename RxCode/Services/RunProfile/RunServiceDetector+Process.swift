import Darwin
import Foundation

/// PID and birth time stay stable across exec and reparenting. Never signal a
/// bare PID remembered from an earlier discovery pass.
nonisolated struct RunProcess: Sendable, Hashable {
    let pid: pid_t
    private let start: UInt64

    private static func snapshot(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, pid != getpid(),
              proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid(), info.pbi_status != SZOMB else { return nil }
        return info
    }

    init?(_ pid: pid_t, parent: pid_t? = nil) {
        guard let info = Self.snapshot(pid),
              parent == nil || pid_t(info.pbi_ppid) == parent else { return nil }
        self.pid = pid
        start = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    var isAlive: Bool { RunProcess(pid) == self }

    var leadsGroup: Bool {
        pid != getpgrp() && getpgid(pid) == pid && RunProcess(pid, parent: getpid()) == self
    }

    func belongs(to root: RunProcess) -> Bool {
        var current = pid
        while current != root.pid {
            guard let info = Self.snapshot(current) else { return false }
            current = pid_t(info.pbi_ppid)
        }
        return root.isAlive && isAlive
    }

    private func pids(_ list: (pid_t, UnsafeMutableRawPointer?, Int32) -> Int32) -> ArraySlice<pid_t> {
        var buffer = [pid_t](repeating: 0, count: 32)
        while true {
            let count = buffer.withUnsafeMutableBytes { list(pid, $0.baseAddress, Int32($0.count)) }
            if count < buffer.count { return buffer.prefix(max(0, Int(count))) }
            buffer += [pid_t](repeating: 0, count: buffer.count)
        }
    }

    /// A short-lived wrapper can exit between discoveries. Its isolated group
    /// can still contain children, even though they have been adopted by init.
    /// Refuse to use a group ID with a different live leader.
    func remainingMembers(wasIsolated: Bool) -> Set<RunProcess> {
        guard getpgid(pid) == -1, errno == ESRCH else { return [] }
        return Set(pids(proc_listpgrppids).compactMap { member in
            guard let process = RunProcess(member), getpgid(member) == pid,
                  wasIsolated || getsid(member) == pid else { return nil }
            return process
        })
    }

    func descendants() -> Set<RunProcess> {
        guard isAlive else { return [] }
        var result: Set<RunProcess> = [self]
        var pending = [self]
        while let next = pending.popLast() {
            let children = next.pids(proc_listchildpids)
            guard next.isAlive else { continue }
            for pid in children {
                if let child = RunProcess(pid, parent: next.pid), result.insert(child).inserted {
                    pending.append(child)
                }
            }
        }
        return result
    }

    func listeners(executionID: UUID) -> [RunListener] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let size = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard size > 0, isAlive else { return [] }
        return fds.prefix(Int(size) / stride).compactMap { fd in
            guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { return nil }
            return RunListener(owner: self, fd: fd.proc_fd, executionID: executionID)
        }
    }
}

/// Keep the kernel's socket generation as well as the descriptor. Both the
/// descriptor and the port can be reused by the same still-running process.
nonisolated struct RunListener: Hashable, Sendable {
    let host: String
    let port: Int
    let executionID: UUID
    let owner: RunProcess
    private let fd: Int32
    private let generation: UInt64

    var stillListening: Bool {
        RunListener(owner: owner, fd: fd, executionID: executionID) == self && owner.isAlive
    }

    fileprivate init?(owner: RunProcess, fd: Int32, executionID: UUID) {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(owner.pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
              info.psi.soi_kind == SOCKINFO_TCP,
              info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
        let endpoint = info.psi.soi_proto.pri_tcp.tcpsi_ini
        switch info.psi.soi_family {
        case AF_INET:
            let address = endpoint.insi_laddr.ina_46.i46a_addr4.s_addr.bigEndian
            guard address == INADDR_ANY || address == INADDR_LOOPBACK else { return nil }
            host = "127.0.0.1"
        case AF_INET6:
            let isLocal = withUnsafeBytes(of: endpoint.insi_laddr.ina_6) { bytes in
                bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] <= 1
            }
            guard isLocal else { return nil }
            host = "::1"
        default:
            return nil
        }
        self.executionID = executionID
        self.owner = owner
        self.fd = fd
        self.generation = endpoint.insi_gencnt
        self.port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: endpoint.insi_lport)))
    }
}
