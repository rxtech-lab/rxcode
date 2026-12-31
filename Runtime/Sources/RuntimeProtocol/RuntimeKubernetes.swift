import Foundation

/// Allowlisted Kubernetes and Helm inspection commands on a remote runtime.
/// Secret values and kubeconfig credentials are never returned.
public enum RuntimeKubernetesCommand: Codable, Sendable, Equatable {
    case config
    case useContext(name: String)
    case list(kind: String, context: String, namespace: String?, metadataOnly: Bool, isNamespaced: Bool)
    case describe(kind: String, name: String, context: String, namespace: String?)
    case logs(pod: String, context: String, namespace: String, container: String?)
    case metrics(context: String, nodes: Bool, resourceName: String?, selector: String?, namespace: String?)
    case perform(action: RuntimeKubernetesAction, kind: String, name: String, uid: String, context: String, namespace: String?)
    case helm(RuntimeHelmCommand)
}

public enum RuntimeKubernetesAction: Codable, Sendable, Equatable {
    case scale(replicas: Int, currentReplicas: Int)
    case restart
    case delete
}

public enum RuntimeHelmCommand: Codable, Sendable, Equatable {
    case releases(context: String, namespace: String?, offset: Int)
    case charts
    case versions(chart: String)
    case show(part: String, chart: String, version: String)
    case repositories
    case plugins
}

public struct RuntimeKubernetesReply: Codable, Sendable, Equatable {
    public var output: String?
    public var contexts: [String]?
    public var currentContext: String?

    public init(output: String? = nil, contexts: [String]? = nil, currentContext: String? = nil) {
        self.output = output
        self.contexts = contexts
        self.currentContext = currentContext
    }
}
