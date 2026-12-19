import Foundation

nonisolated struct KubeConfig: Sendable, Equatable {
    let contexts: [String]
    let current: String?
}

nonisolated enum KubeAction: Sendable, Equatable {
    case scale(Int), restart, delete
}

nonisolated protocol KubernetesClient: Sendable {
    func config() async throws -> KubeConfig
    func metrics(context: String, resource: KubeResource?) async throws -> KubeSample
    func useContext(_ name: String) async throws
    func list(_ kind: KubeKind, context: String, namespace: String?) async throws -> [KubeResource]
    func describe(_ resource: KubeResource, context: String) async throws -> String
    func logs(_ resource: KubeResource, context: String, container: String?) async throws -> String
    func perform(_ action: KubeAction, on resource: KubeResource, context: String) async throws
}

nonisolated struct Kubectl: KubernetesClient {
    typealias Run = @Sendable ([String]) async throws -> String
    private let run: Run

    init(run: @escaping Run = { try await Kubectl.execute($0) }) {
        self.run = run
    }

    func config() async throws -> KubeConfig {
        // Keep credentials out of stdout. NUL separators preserve spaces in names
        // and distinguish an unset current context from the first available one.
        let query = #"jsonpath={.current-context}{"\u0000"}{range .contexts[*]}{.name}{"\u0000"}{end}"#
        let output = try await run(["config", "view", "-o", query])
        guard output.last == "\0" else { throw Failure("Could not read Kubernetes contexts.") }
        let fields = output.dropLast().split(separator: "\0", omittingEmptySubsequences: false)
        let contexts = fields.dropFirst().map(String.init)
        let current = String(fields[0])
        return KubeConfig(contexts: contexts, current: contexts.contains(current) ? current : nil)
    }

    func useContext(_ name: String) async throws {
        guard !name.isEmpty, !name.contains("\0") else { throw Failure("Choose a Kubernetes context.") }
        _ = try await run(["config", "use-context", "--", name])
    }

    @concurrent
    func list(_ kind: KubeKind, context: String, namespace: String?) async throws -> [KubeResource] {
        let flags = try scope(context, kind: kind, namespace: namespace, allowAll: true)
        if kind.metadataOnly {
            // Do not capture secret values, config contents or full custom resources in stdout.
            let query = #"jsonpath={range .items[*]}{.metadata.name}{"\u0000"}{.metadata.namespace}{"\u0000"}{.metadata.uid}{"\u0000"}{.metadata.creationTimestamp}{"\u0000"}{.metadata.deletionTimestamp}{"\u0000"}{.kind}{"\u0000"}{end}"#
            let output = try await run(["get", kind.rawValue, "-o", query] + flags)
            try Task.checkCancellation()
            let fields = output.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
            guard output.isEmpty || output.last == "\0", fields.count.isMultiple(of: 6) else {
                throw Failure("Could not read Kubernetes metadata.")
            }
            return stride(from: 0, to: fields.count, by: 6).map { i in
                let terminating = !fields[i+4].isEmpty
                return KubeResource(id: fields[i+2], kind: kind, name: fields[i],
                    namespace: kind.isNamespaced ? fields[i+1] : nil, status: terminating ? "Terminating" : "Created",
                    health: terminating ? .warning : .neutral, detail: fields[i+5], ready: nil, restarts: nil,
                    replicas: nil, containers: [], createdAt: try? Date(fields[i+3], strategy: .iso8601))
            }
        }
        let output = try await run(["get", kind.rawValue, "-o", "json"] + flags)
        try Task.checkCancellation()
        return try KubeResource.decode(Data(output.utf8), kind: kind)
    }

    func describe(_ resource: KubeResource, context: String) async throws -> String {
        guard resource.kind != .secrets else { throw Failure("Only secret metadata is available.") }
        let flags = try scope(context, kind: resource.kind, namespace: resource.namespace)
        return try await run(["describe", try target(resource)] + flags)
    }

    func logs(_ resource: KubeResource, context: String, container: String?) async throws -> String {
        guard resource.kind == .pods else { throw Failure("Choose a pod to view logs.") }
        let flags = try scope(context, kind: resource.kind, namespace: resource.namespace)
        var args = ["logs", try target(resource), "--tail=200", "--limit-bytes=262144"]
        if let container {
            guard resource.containers.contains(container), !container.contains("\0") else {
                throw Failure("Choose a container in this pod.")
            }
            args.append("--container=\(container)")
        }
        return try await run(args + flags)
    }

    func perform(_ action: KubeAction, on resource: KubeResource, context: String) async throws {
        let flags = try scope(context, kind: resource.kind, namespace: resource.namespace)
        let name = try target(resource)
        let args: [String]
        switch (action, resource.kind) {
        case (.scale(let count), .deployments), (.scale(let count), .statefulsets):
            guard (0...Int(Int32.max)).contains(count), let current = resource.replicas else {
                throw Failure("Choose a valid replica count.")
            }
            args = ["scale", name, "--replicas=\(count)", "--current-replicas=\(current)"]
        case (.restart, .deployments), (.restart, .statefulsets), (.restart, .daemonsets):
            args = ["rollout", "restart", name]
        case (.delete, .pods), (.delete, .deployments):
            args = ["delete", name, "--wait=false"]
        default:
            throw Failure("This action is unavailable for the selected resource.")
        }

        // A terminal may have changed the active context, or a controller may
        // have replaced the selected object while its confirmation was open.
        guard try await config().current == context else {
            throw Failure("The active context changed. Refresh and try again.")
        }
        let uid = try await run(["get", name, "-o", "jsonpath={.metadata.uid}"] + flags)
        guard !uid.isEmpty, uid == resource.id else {
            throw Failure("The selected resource changed. Refresh and try again.")
        }
        _ = try await run(args + flags)
    }

    private func target(_ resource: KubeResource) throws -> String {
        guard resource.name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9.:_-]*/) != nil else {
            throw Failure("Invalid Kubernetes resource name.")
        }
        return "\(resource.kind.rawValue)/\(resource.name)"
    }

    private func scope(_ context: String, kind: KubeKind, namespace: String?, allowAll: Bool = false) throws -> [String] {
        guard !context.isEmpty, !context.contains("\0") else { throw Failure("Choose a Kubernetes context.") }
        var flags = ["--context=\(context)", "--request-timeout=15s"]
        if kind.isNamespaced {
            if let namespace, !namespace.isEmpty, !namespace.contains("\0") {
                flags.append("--namespace=\(namespace)")
            } else if allowAll && namespace == nil {
                flags.append("--all-namespaces")
            } else {
                throw Failure("Choose a Kubernetes namespace.")
            }
        }
        return flags
    }

    @concurrent
    static func executionEnvironment() async throws -> (executable: String, environment: [String: String]) {
        var environment = ProcessInfo.processInfo.environment
        KubeConfigFiles.apply(to: &environment)
        let shellPath = await ShellPathResolver.shared.current()
        let path = [shellPath, environment["PATH"], "/opt/homebrew/bin", "/usr/local/bin"]
            .compactMap { $0 }.joined(separator: ":")
        environment["PATH"] = path // kubeconfig authentication plugins also use PATH.
        let candidates = path.split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/kubectl" }
        guard let executable = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw Failure("Install kubectl and configure a cluster to use Kubernetes in RxCode.")
        }
        return (executable, environment)
    }

    @concurrent
    static func execute(_ arguments: [String]) async throws -> String {
        let (executable, environment) = try await executionEnvironment()
        try Task.checkCancellation()
        let result = try await WebDesignProcess.run(
            executable: executable, arguments: arguments, cwd: FileManager.default.homeDirectoryForCurrentUser,
            environment: environment, timeout: .seconds(30)
        )
        guard result.exitCode == 0 else {
            throw Failure(diagnostics: result.stderr, status: result.exitCode)
        }
        return result.stdout
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }

        // Never surface raw diagnostics from credential helpers or the API server.
        init(diagnostics: String, status: Int32) {
            let text = diagnostics.lowercased()
            if text.contains("forbidden") {
                self.init("Access denied. Check your Kubernetes permissions for this resource.")
            } else if text.contains("unauthorized") || text.contains("credential") || text.contains("logged in") {
                self.init("Kubernetes authentication failed. Renew your credentials and try again.")
            } else if text.contains("context") || text.contains("kubeconfig") {
                self.init("Check your kubeconfig and refresh the available contexts.")
            } else if text.contains("notfound") {
                self.init("This resource was not found. Refresh and try again.")
            } else if text.contains("connect") || text.contains("timeout") || text.contains("deadline exceeded") {
                self.init("Could not reach the cluster. Check your network and selected context.")
            } else {
                self.init("kubectl failed (exit \(status)). Check the cluster and your configuration.")
            }
        }
    }
}

nonisolated struct KubeSample: Sendable, Equatable {
    let time: Date
    let cpu: Double
    let memory: Double

    // kubectl top prints node percentages between CPU and memory. Missing readings
    // must not silently count as zero usage.
    static func parse(_ output: String, nodes: Bool, at date: Date = Date()) -> KubeSample? {
        var cpu = 0.0, memory = 0.0
        let rows = output.split(whereSeparator: \.isNewline)
        guard !rows.isEmpty else { return nil }
        for row in rows {
            let fields = row.split(whereSeparator: \.isWhitespace)
            guard fields.count >= (nodes ? 4 : 3),
                  let cores = quantity(fields[1], units: ["m": 0.001, "u": 1e-6, "n": 1e-9]),
                  let bytes = quantity(fields[nodes ? 3 : 2], units: ["Ki": 1024, "Mi": 1048576, "Gi": 1073741824])
            else { return nil }
            cpu += cores
            memory += bytes
        }
        return KubeSample(time: date, cpu: cpu, memory: memory)
    }

    private static func quantity(_ text: Substring, units: [String: Double]) -> Double? {
        let number = text.prefix { $0.isNumber || $0 == "." }
        let unit = String(text.dropFirst(number.count))
        guard let value = Double(number), let scale = unit.isEmpty ? 1 : units[unit] else { return nil }
        return value * scale
    }
}

extension KubernetesClient {
    func metrics(context: String, resource: KubeResource?) async throws -> KubeSample {
        throw CocoaError(.featureUnsupported)
    }
}

extension Kubectl {
    @concurrent
    func metrics(context: String, resource: KubeResource?) async throws -> KubeSample {
        let nodes = resource == nil || resource?.kind == .nodes
        var args = ["top", nodes ? "nodes" : "pods", "--no-headers"]
        if let resource {
            switch resource.kind {
            case .nodes, .pods:
                _ = try target(resource)
                args.append(resource.name)
            case .deployments, .daemonsets, .statefulsets, .replicasets:
                guard let selector = resource.selector, !selector.isEmpty else {
                    throw Failure("This workload has no pod selector.")
                }
                args.append("--selector=\(selector)")
            default: throw Failure("No metrics for this resource.")
            }
        }
        args += try scope(context, kind: nodes ? .nodes : .pods, namespace: resource?.namespace)
        let output = try await run(args)
        guard let sample = KubeSample.parse(output, nodes: nodes) else {
            throw Failure("Waiting for metrics for this selection.")
        }
        return sample
    }
}
