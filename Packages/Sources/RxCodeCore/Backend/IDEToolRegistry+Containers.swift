/// Built-in tools for the Kubernetes and Containers windows. Mutations require
/// native confirmation in the calling thread, including in bypass mode.
public enum IDEContainerTool: String, CaseIterable, Sendable {
    case contexts = "ide__kubernetes_contexts"
    case resources = "ide__kubernetes_list"
    case metrics = "ide__kubernetes_metrics"
    case workload = "ide__kubernetes_action"
    case helmList = "ide__kubernetes_helm_list"
    case helmInstall = "ide__kubernetes_helm_install"
    case dockerContexts = "ide__docker_contexts"
    case inventory = "ide__docker_inventory"
    case search = "ide__docker_search"
    case container = "ide__docker_action"

    public var readOnly: Bool {
        switch self {
        case .contexts, .resources, .metrics, .helmList, .dockerContexts, .inventory, .search: true
        case .workload, .helmInstall, .container: false
        }
    }

    public var descriptor: IDETool {
        let text: JSONValue = ["type": "string", "minLength": 1, "maxLength": 512]
        let runtime: JSONValue = ["type": "string", "enum": ["apple", "docker"]]
        let page: JSONValue = ["type": "integer", "minimum": 1, "maximum": 100000]
        func tool(_ description: String, _ properties: [String: JSONValue] = [:], _ required: [JSONValue] = []) -> IDETool {
            IDETool(name: rawValue, description: description, visibility: .alwaysIDEOnly, inputSchema: [
                "type": "object", "properties": .object(properties),
                "required": .array(required), "additionalProperties": false
            ])
        }
        switch self {
        case .contexts:
            return tool("List configured Kubernetes contexts, the active context and supported resource kinds. No credentials.")
        case .resources:
            return tool("List Kubernetes resource health and identifying metadata in an explicit context. Use a plural kind from ide__kubernetes_contexts. Omit namespace for all namespaces or cluster-scoped kinds. Optionally filter by exact name. Pages start at 1.",
                        ["context": text, "namespace": text, "kind": text, "name": text, "page": page], ["context", "kind"])
        case .metrics:
            return tool("Read current CPU and memory usage. Pass only context for cluster totals. For a single resource add kind, name and namespace (omit namespace for nodes). Requires Kubernetes Metrics API.",
                        ["context": text, "namespace": text, "name": text,
                         "kind": ["type": "string", "enum": ["nodes", "pods", "deployments", "statefulsets", "daemonsets", "replicasets"]]],
                        ["context"])
        case .workload:
            return tool("With user confirmation, restart a deployment, statefulset or daemonset, scale a deployment or statefulset (pass replicas), or delete a pod or deployment. Pass the current context and exact target from ide__kubernetes_list.",
                        ["context": text, "namespace": text, "kind": ["type": "string", "enum": ["pods", "deployments", "statefulsets", "daemonsets"]],
                         "name": text, "uid": text, "action": ["type": "string", "enum": ["scale", "restart", "delete"]],
                         "replicas": ["type": "integer", "minimum": 0, "maximum": 2147483647]],
                        ["context", "namespace", "kind", "name", "uid", "action"])
        case .helmList:
            return tool("List Helm repository names, available charts, installed plugins or releases. Pass context and optional namespace only for releases. Pages start at 1.",
                        ["resource": ["type": "string", "enum": ["repositories", "charts", "plugins", "releases"]],
                         "context": text, "namespace": text, "page": page], ["resource"])
        case .helmInstall:
            return tool("With user confirmation, install a Helm chart from a configured repository using its default values in an existing namespace of the active context. Pass the exact repo/chart and version from ide__kubernetes_helm_list.",
                        ["context": text, "namespace": text, "chart": text, "version": text, "release": text],
                        ["context", "namespace", "chart", "version", "release"])
        case .dockerContexts:
            return tool("List Docker CLI context names and current context without endpoint or credential details.")
        case .inventory:
            return tool("List containers, images, volumes or current container stats. For runtime docker pass a Docker CLI context from ide__docker_contexts. For runtime apple (RxCode’s Containers window), omit context. Pages start at 1.",
                        ["runtime": runtime, "context": text, "resource": ["type": "string", "enum": ["containers", "images", "volumes", "stats"]],
                         "page": page], ["runtime", "resource"])
        case .search:
            return tool("Search Docker Hub for public image repositories. Omit query to list official images. Pages start at 1.",
                        ["query": text, "page": page])
        case .container:
            return tool("With user confirmation, start a stopped container, stop or restart a running one, delete a stopped one by exact ID from ide__docker_inventory, or pull a Docker Hub image by reference. For runtime docker pass the current Docker CLI context. For runtime apple omit context.",
                        ["runtime": runtime, "context": text,
                         "action": ["type": "string", "enum": ["start", "stop", "restart", "delete", "pull"]], "target": text],
                        ["runtime", "action", "target"])
        }
    }

    public static let tools = allCases.map(\.descriptor)
    public static let readOnlyNames = Set(allCases.filter(\.readOnly).map(\.rawValue))
}
