import Foundation
import RuntimeProtocol
import RxCodeChatKit

/// Routes `KubernetesClient` requests to a paired remote runtime over `RuntimeProtocol`.
nonisolated struct RemoteKubectl: KubernetesClient {
    typealias Send = @Sendable (RuntimeKubernetesCommand) async throws -> RuntimeKubernetesReply

    let machineID: String
    private let send: Send

    init(
        machineID: String,
        send: Send? = nil
    ) {
        self.machineID = machineID
        if let send {
            self.send = send
        } else {
            self.send = { command in
                try await RemoteAgents.kubernetes(command, on: machineID)
            }
        }
    }

    func config() async throws -> KubeConfig {
        let reply = try await send(.config)
        let contexts = reply.contexts ?? []
        let current = reply.currentContext.flatMap { contexts.contains($0) ? $0 : nil }
        return KubeConfig(contexts: contexts, current: current)
    }

    func useContext(_ name: String) async throws {
        guard !name.isEmpty, !name.contains("\0") else {
            throw Failure("Choose a Kubernetes context.")
        }
        _ = try await send(.useContext(name: name))
    }

    @concurrent
    func list(_ kind: KubeKind, context: String, namespace: String?) async throws -> [KubeResource] {
        let reply = try await send(.list(
            kind: kind.rawValue,
            context: context,
            namespace: kind.isNamespaced ? namespace : nil,
            metadataOnly: kind.metadataOnly,
            isNamespaced: kind.isNamespaced
        ))
        try Task.checkCancellation()
        let output = reply.output ?? ""
        if kind.metadataOnly {
            let fields = output.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
            guard output.isEmpty || output.last == "\0", fields.count.isMultiple(of: 6) else {
                throw Failure("Could not read Kubernetes metadata from remote runtime.")
            }
            return stride(from: 0, to: fields.count, by: 6).map { i in
                let terminating = !fields[i + 4].isEmpty
                return KubeResource(
                    id: fields[i + 2],
                    kind: kind,
                    name: fields[i],
                    namespace: kind.isNamespaced ? fields[i + 1] : nil,
                    status: terminating ? "Terminating" : "Created",
                    health: terminating ? .warning : .neutral,
                    detail: fields[i + 5],
                    ready: nil,
                    restarts: nil,
                    replicas: nil,
                    containers: [],
                    createdAt: try? Date(fields[i + 3], strategy: .iso8601)
                )
            }
        }
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return try KubeResource.decode(Data(output.utf8), kind: kind)
    }

    func describe(_ resource: KubeResource, context: String) async throws -> String {
        guard resource.kind != .secrets else { throw Failure("Only secret metadata is available.") }
        let reply = try await send(.describe(
            kind: resource.kind.rawValue,
            name: resource.name,
            context: context,
            namespace: resource.kind.isNamespaced ? resource.namespace : nil
        ))
        return reply.output ?? ""
    }

    func logs(_ resource: KubeResource, context: String, container: String?) async throws -> String {
        guard resource.kind == .pods, let namespace = resource.namespace else {
            throw Failure("Choose a pod to view logs.")
        }
        let reply = try await send(.logs(
            pod: resource.name,
            context: context,
            namespace: namespace,
            container: container
        ))
        return reply.output ?? ""
    }

    @concurrent
    func metrics(context: String, resource: KubeResource?) async throws -> KubeSample {
        let nodes = resource == nil || resource?.kind == .nodes
        var resourceName: String?
        var selector: String?
        if let resource {
            switch resource.kind {
            case .nodes, .pods:
                resourceName = resource.name
            case .deployments, .daemonsets, .statefulsets, .replicasets:
                guard let query = resource.selector, !query.isEmpty else {
                    throw Failure("This workload has no pod selector.")
                }
                selector = query
            default:
                throw Failure("No metrics for this resource.")
            }
        }
        let reply = try await send(.metrics(
            context: context,
            nodes: nodes,
            resourceName: resourceName,
            selector: selector,
            namespace: nodes ? nil : resource?.namespace
        ))
        guard let sample = KubeSample.parse(reply.output ?? "", nodes: nodes) else {
            throw Failure("Waiting for metrics for this selection.")
        }
        return sample
    }

    func perform(_ action: KubeAction, on resource: KubeResource, context: String) async throws {
        let mapped: RuntimeKubernetesAction
        switch action {
        case .scale(let count):
            guard let current = resource.replicas else {
                throw Failure("Choose a valid replica count.")
            }
            mapped = .scale(replicas: count, currentReplicas: current)
        case .restart:
            mapped = .restart
        case .delete:
            mapped = .delete
        }
        _ = try await send(.perform(
            action: mapped,
            kind: resource.kind.rawValue,
            name: resource.name,
            uid: resource.id,
            context: context,
            namespace: resource.kind.isNamespaced ? resource.namespace : nil
        ))
    }

    static func helm(
        machineID: String,
        currentContext: @escaping @Sendable () async throws -> String?,
        send: Send? = nil
    ) -> Helm {
        RemoteHelm.make(machineID: machineID, currentContext: currentContext, send: send)
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

/// Builds a read-only `Helm` client backed by `RuntimeKubernetesCommand.helm` on a remote runtime.
nonisolated enum RemoteHelm {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func make(
        machineID: String,
        currentContext: @escaping @Sendable () async throws -> String?,
        send: RemoteKubectl.Send? = nil
    ) -> Helm {
        let transport: RemoteKubectl.Send = send ?? { command in
            try await RemoteAgents.kubernetes(command, on: machineID)
        }
        return Helm(
            run: { arguments in
                let command = try translate(arguments)
                guard let command else { return "[]" }
                let reply = try await transport(.helm(command))
                return reply.output ?? ""
            },
            currentContext: currentContext
        )
    }

    /// Maps `Helm`'s read-only CLI invocations to typed `RuntimeHelmCommand` values.
    static func translate(_ arguments: [String]) throws -> RuntimeHelmCommand? {
        if arguments.starts(with: ["list"]) {
            let offset = value(prefix: "--offset=", in: arguments).flatMap(Int.init) ?? 0
            guard let context = value(prefix: "--kube-context=", in: arguments) else {
                throw Failure("Choose a Kubernetes context.")
            }
            let namespace = value(prefix: "--namespace=", in: arguments)
            return .releases(context: context, namespace: namespace, offset: max(0, offset))
        }
        if arguments.starts(with: ["search", "repo"]) {
            if arguments.contains("--versions"), arguments.count >= 3 {
                return .versions(chart: arguments[2])
            }
            return .charts
        }
        if arguments.starts(with: ["show"]), arguments.count >= 3,
           let version = value(prefix: "--version=", in: arguments) {
            return .show(part: arguments[1], chart: arguments[2], version: version)
        }
        if arguments.starts(with: ["repo", "list"]) {
            return .repositories
        }
        if arguments.starts(with: ["plugin", "list"]) {
            return .plugins
        }
        throw Failure("Modifying Helm configuration is only supported for This Mac.")
    }

    private static func value(prefix: String, in arguments: [String]) -> String? {
        arguments.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
}
