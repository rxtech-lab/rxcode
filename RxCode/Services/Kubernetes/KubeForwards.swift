import Foundation
import Observation

nonisolated struct KubeForward: Identifiable, Sendable {
    let id = UUID()
    let context: String
    let namespace: String
    let target: String
    let uid: String
    let local: Int
    let remote: Int
    var ready = false
    var address: String { "127.0.0.1:\(local)" }
    var arguments: [String] {
        ["port-forward", target, "\(local):\(remote)", "--address=127.0.0.1", "--context=\(context)",
         "--namespace=\(namespace)", "--pod-running-timeout=30s"]
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    init(context: String, item: KubeResource, local: Int, remote: Int) throws {
        guard !context.isEmpty, !context.contains("\0"), let namespace = item.namespace,
              namespace.count <= 63, namespace.wholeMatch(of: /[a-z0-9](?:[-a-z0-9]*[a-z0-9])?/) != nil,
              item.kind == .pods || item.kind == .services, !item.id.isEmpty, item.status != "Terminating",
              item.name.wholeMatch(of: /[a-z0-9][a-z0-9.-]*/) != nil else {
            throw Failure("Choose a pod or service in a namespace.")
        }
        guard (1...65535).contains(local), (1...65535).contains(remote) else {
            throw Failure("Enter ports between 1 and 65535.")
        }
        self.context = context
        self.namespace = namespace
        self.target = "\(item.kind == .pods ? "pod" : "service")/\(item.name)"
        self.uid = item.id
        self.local = local
        self.remote = remote
    }

    /// Wait for kubectl's bind confirmation. Never relay diagnostics or API output.
    @concurrent
    static func run(_ route: KubeForward, ready: @escaping @Sendable () async -> Void) async throws {
        guard try await Kubectl().config().current == route.context else {
            throw Failure("The context changed. Refresh and choose a target again.")
        }
        let uid = try await Kubectl.execute([
            "get", route.target, "--context=\(route.context)", "--namespace=\(route.namespace)",
            "--request-timeout=15s", "-o", "jsonpath={.metadata.uid}"
        ])
        guard uid == route.uid else {
            throw Failure("The target changed. Refresh and choose a target again.")
        }
        let tool = try await Kubectl.executionEnvironment()
        let process = Process()
        process.executableURL = URL(filePath: tool.executable)
        process.arguments = route.arguments
        process.environment = tool.environment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output

        try Task.checkCancellation()
        try AgentProcessLifetime.run(process)
        try? output.fileHandleForWriting.close()
        defer {
            if process.isRunning { process.terminate() }
            try? output.fileHandleForReading.close()
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            var bound = false
            for try await line in output.fileHandleForReading.bytes.lines {
                try Task.checkCancellation()
                if !bound, line.hasPrefix("Forwarding from \(route.address) -> ") {
                    bound = true
                    await ready()
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

@MainActor @Observable
final class KubeForwards {
    typealias Run = @Sendable (KubeForward, @escaping @Sendable () async -> Void) async throws -> Void
    private let run: Run
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    private(set) var routes: [KubeForward] = []
    var error: String?

    init(run: @escaping Run = { try await KubeForward.run($0, ready: $1) }) {
        self.run = run
    }

    func start(_ route: KubeForward) throws {
        guard !routes.contains(where: { $0.local == route.local }) else {
            throw KubeForward.Failure("Another forward already uses this local port.")
        }
        error = nil
        routes.append(route)
        tasks[route.id] = Task { [weak self, run] in
            do {
                try Task.checkCancellation()
                try await run(route) { [weak self] in
                    await self?.markReady(route.id)
                }
                self?.ended(route.id)
            } catch {
                self?.ended(route.id, message: (error as? KubeForward.Failure)?.errorDescription)
            }
        }
    }

    private func markReady(_ id: UUID) {
        guard let index = routes.firstIndex(where: { $0.id == id }) else { return }
        routes[index].ready = true
    }

    private func ended(_ id: UUID, message: String? = nil) {
        guard let route = routes.first(where: { $0.id == id }) else { return }
        stop(id)
        error = message ?? (route.ready
            ? "Forwarding to \(route.target) ended. Check the selected pod or service."
            : "Could not forward \(route.address). Check the local port, target and Kubernetes permissions.")
    }

    func stop(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        routes.removeAll { $0.id == id }
    }

    func stopAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        routes.removeAll()
        error = nil
    }
}
