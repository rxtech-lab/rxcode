import Darwin
import Foundation

/// One detector belongs to one launch. The wrapper owns the PTY, setup and
/// cleanup. Only the PID written by the main subshell and its live descendants
/// can supply a service, even if setup prints a convincing local URL.
actor RunServiceDetector {
    private let wrapper: RunProcess?
    private let isolatedGroup: Bool
    private let markerURL: URL
    private let executionID: UUID
    private var main: RunProcess?
    private var tracked = Set<RunProcess>()
    private var verified = Set<RunListener>()
    private let inheritedSockets: Set<UInt64>
    private var excludedPorts: Set<Int>
    private var retries = [RunListener: Retry]()
    private var stopped = false

    private struct Retry {
        var delay = Duration.milliseconds(250)
        var next = ContinuousClock.now
    }

    init(wrapperPID: pid_t, executionID: UUID, command: String, markerURL: URL) {
        self.wrapper = RunProcess(wrapperPID, parent: getpid())
        self.isolatedGroup = wrapper?.leadsGroup == true
        self.markerURL = markerURL
        self.executionID = executionID
        // The PTY child can inherit RxCode's own listeners, including the route
        // proxy. A new socket on the same port still belongs to the command.
        self.inheritedSockets = Set(wrapper?.listeners(executionID: executionID).map(\.generation) ?? [])
        self.excludedPorts = Self.debugPorts(command)
    }

    private func mainProcess() -> RunProcess? {
        guard !stopped, let wrapper, wrapper.isAlive else { return nil }
        if let main { return main.isAlive ? main : nil }
        guard let marker = try? String(contentsOf: markerURL, encoding: .utf8),
              let pid = pid_t(marker.trimmingCharacters(in: .whitespacesAndNewlines)),
              let process = RunProcess(pid, parent: wrapper.pid) else { return nil }
        main = process
        return process
    }

    func discover(output: String) async -> [RunListener] {
        guard let main = mainProcess(), !Task.isCancelled else { return [] }
        let processes = main.descendants()
        tracked = tracked.filter(\.isAlive).union(processes)
        excludedPorts.formUnion(Self.debugPorts(output))
        let hints = Set(output.matches(of: #/https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):([0-9]+)/#)
            .compactMap { Int($0.1) })
        let candidates = Set(processes.flatMap { $0.listeners(executionID: executionID) })
            .filter { !excludedPorts.contains($0.port) && !inheritedSockets.contains($0.generation) }
        verified.formIntersection(candidates)
        retries = retries.filter { candidates.contains($0.key) }
        let pending = candidates.subtracting(verified).filter { listener in
            guard let retry = retries[listener] else { return true }
            return ContinuousClock.now >= retry.next
        }.sorted {
            if hints.contains($0.port) != hints.contains($1.port) { return hints.contains($0.port) }
            return $0.port < $1.port
        }

        // Bound parallel probes so e.g. an emulator opening many raw sockets
        // cannot flood the host. A successful listener needs no more probes
        // until its socket generation changes.
        await withTaskGroup(of: (RunListener, Bool).self) { group in
            for listener in pending.prefix(8) {
                group.addTask { (listener, await Self.isHTTP(listener)) }
            }
            for await (listener, responds) in group {
                guard !stopped, !Task.isCancelled, listener.stillListening else { continue }
                if responds {
                    verified.insert(listener)
                    retries.removeValue(forKey: listener)
                } else {
                    var retry = retries[listener] ?? Retry()
                    retry.next = .now + retry.delay
                    retry.delay = min(.seconds(15), retry.delay * 2)
                    retries[listener] = retry
                }
            }
        }
        guard mainProcess() == main, !Task.isCancelled else { return [] }
        return verified.filter(\.stillListening).sorted {
            $0.port == $1.port ? $0.host < $1.host : $0.port < $1.port
        }
    }

    /// A previously verified PID cannot acquire a new parent while the main
    /// process and that PID are still alive, except via orphaning. Check
    /// ancestry too so orphaned children stop receiving requests immediately.
    func owns(_ listener: RunListener) -> Bool {
        guard verified.contains(listener), let main = mainProcess(),
              listener.owner.belongs(to: main) else { return false }
        return listener.stillListening
    }

    /// Gracefully stop the isolated PTY process group. If isolation is missing
    /// or the wrapper has exited, only signal previously identified processes.
    func terminate() async {
        guard !stopped else { return }
        stopped = true
        verified.removeAll()
        guard let wrapper else { return }
        tracked.formUnion(wrapper.descendants())
        tracked.formUnion(wrapper.remainingMembers(wasIsolated: isolatedGroup))
        signal(SIGTERM, wrapper: wrapper)
        for _ in 0..<12 {
            tracked = tracked.filter(\.isAlive)
            if tracked.isEmpty {
                // A signal handler may have started another child during exit.
                tracked = wrapper.remainingMembers(wasIsolated: isolatedGroup)
                if tracked.isEmpty { return }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        tracked.formUnion(wrapper.descendants())
        tracked.formUnion(wrapper.remainingMembers(wasIsolated: isolatedGroup))
        signal(SIGKILL, wrapper: wrapper)
        // Wait for descriptor release before the allocator offers these
        // ports to a queued rerun.
        for _ in 0..<10 where tracked.contains(where: \.isAlive) {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func signal(_ signal: Int32, wrapper: RunProcess) {
        let sentToGroup = wrapper.leadsGroup && kill(-wrapper.pid, signal) == 0
        for process in tracked where !sentToGroup || getpgid(process.pid) != wrapper.pid {
            if process.isAlive { kill(process.pid, signal) }
        }
    }

    private static func debugPorts(_ text: String) -> Set<Int> {
        var ports: Set<Int> = [9229, 9230, 9222, 5858]
        for match in text.matches(of: #/(?:--inspect(?:-brk|-port|-wait)?|--remote-debugging-port|--debug-port|debugpy +--listen|Debugger listening on ws://|DevTools listening on ws://)[= ]*(?:\[[^\]]+\]:|[\w.\-]+:)?([0-9]+)/#) {
            if let port = Int(match.1) { ports.insert(port) }
        }
        return ports
    }

    private static func isHTTP(_ listener: RunListener) async -> Bool {
        let host = listener.host == "::1" ? "[::1]" : listener.host
        guard !Task.isCancelled, listener.stillListening,
              let url = URL(string: "http://\(host):\(listener.port)/") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("close", forHTTPHeaderField: "Connection")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 2
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let result = try? await session.data(for: request, delegate: NoRedirects())
        return result?.1 is HTTPURLResponse
    }
}

private nonisolated final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
