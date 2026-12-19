import Foundation

nonisolated enum KubeHealth: String, Sendable, Hashable, CaseIterable {
    case healthy, warning, failed, neutral
}

nonisolated struct KubeResource: Sendable, Identifiable, Hashable {
    let id: String
    let kind: KubeKind
    let name: String
    let namespace: String?
    let status: String
    let health: KubeHealth
    let detail: String
    let ready: String?
    let restarts: Int?
    let replicas: Int?
    let containers: [String]
    let createdAt: Date?
    var lastObservedAt: Date?
    var labels: [String: String] = [:]
    var controller: String?
    var nodeName: String?
    var podIP: String?
    var selector: String?
    var imagesByContainer: [String: String] = [:]
    var phase: String?
    var version: String?

    var hasMetrics: Bool {
        switch kind {
        case .pods, .nodes: true
        case .deployments, .statefulsets, .replicasets, .daemonsets: selector != nil
        default: false
        }
    }

    var application: String? {
        labels["app.kubernetes.io/part-of"] ?? labels["app.kubernetes.io/name"] ?? labels["app"]
    }

    static func decode(_ data: Data, kind: KubeKind) throws -> [KubeResource] {
        struct ResourceList: Decodable { let items: [KubeItem] }
        let items = try JSONDecoder().decode(ResourceList.self, from: data).items.map { $0.resource(kind) }
        guard kind == .events else { return items }
        return items.sorted { ($0.lastObservedAt ?? .distantPast) > ($1.lastObservedAt ?? .distantPast) }
    }
}

/// Project only the fields needed by the browser. In particular, skip pod
/// environments, command lines, annotations and the contents of mounted files.
private nonisolated struct KubeItem: Decodable {
    struct Metadata: Decodable {
        struct Owner: Decodable {
            let name, kind: String
            let controller: Bool?
        }
        let labels: [String: String]?
        let ownerReferences: [Owner]?
        let name: String
        let namespace, uid, creationTimestamp, deletionTimestamp: String?
    }

    struct Spec: Decodable {
        struct Container: Decodable {
            let name: String
            let image: String?
        }
        struct Template: Decodable {
            struct Pod: Decodable { let containers, initContainers: [Container]? }
            let spec: Pod?
        }
        struct Selector: Decodable {
            struct Expression: Decodable {
                let key, `operator`: String
                let values: [String]?
            }
            let matchLabels: [String: String]?
            let matchExpressions: [Expression]?

            var query: String? {
                var parts = (matchLabels ?? [:]).map { "\($0.key)=\($0.value)" }.sorted()
                for expression in matchExpressions ?? [] {
                    switch expression.operator {
                    case "Exists": parts.append(expression.key)
                    case "DoesNotExist": parts.append("!" + expression.key)
                    case "In", "NotIn":
                        guard let values = expression.values, !values.isEmpty else { return nil }
                        parts.append("\(expression.key) \(expression.operator.lowercased()) (\(values.joined(separator: ",")))")
                    default: return nil
                    }
                }
                return parts.isEmpty ? nil : parts.joined(separator: ",")
            }
        }
        let selector: Selector?
        let template: Template?
        struct Port: Decodable {
            let port: Int
            let `protocol`: String?
        }
        struct Rule: Decodable { let host: String? }

        let containers, initContainers, ephemeralContainers: [Container]?
        let nodeName, schedule, type, clusterIP, externalName, storageClassName, ingressClassName: String?
        let replicas, completions: Int?
        let suspend, paused, unschedulable: Bool?
        let ports: [Port]?
        let rules: [Rule]?
    }

    struct Status: Decodable {
        struct Condition: Decodable {
            let type, status: String
            let reason: String?
        }
        struct Container: Decodable {
            struct State: Decodable {
                struct Reason: Decodable { let reason: String? }
                let waiting, terminated: Reason?
            }
            let ready: Bool?
            let restartCount: Int?
            let state: State?
        }
        struct NodeInfo: Decodable { let kubeletVersion, architecture: String? }
        struct LoadBalancer: Decodable {
            struct Address: Decodable { let ip, hostname: String? }
            let ingress: [Address]?
        }

        let conditions: [Condition]?
        let containerStatuses, initContainerStatuses: [Container]?
        let phase, reason, podIP: String?
        let nodeInfo: NodeInfo?
        let readyReplicas, numberReady, desiredNumberScheduled, succeeded: Int?
        let loadBalancer: LoadBalancer?
        let capacity: [String: String]?
    }

    let metadata: Metadata
    let spec: Spec?
    let status: Status?
    // core/v1 and events.k8s.io/v1 use different names for event text and timestamps.
    struct EventSeries: Decodable { let lastObservedTime: String? }
    let series: EventSeries?
    let eventTime, lastTimestamp, deprecatedLastTimestamp: String?
    let type, reason, message, note: String?

    private func condition(_ type: String) -> Status.Condition? {
        status?.conditions?.first { $0.type == type }
    }

    private func timestamp(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true)))
    }

    func resource(_ kind: KubeKind) -> KubeResource {
        let namespace = kind.isNamespaced ? metadata.namespace : nil
        let created = metadata.creationTimestamp.flatMap(timestamp)
        let observed = kind == .events
            ? [series?.lastObservedTime, lastTimestamp, deprecatedLastTimestamp, eventTime]
                .compactMap { $0.flatMap(timestamp) }.max() ?? created
            : nil
        let template = spec?.template?.spec
        let containers = (template?.containers ?? spec?.containers ?? [])
            + (template?.initContainers ?? spec?.initContainers ?? []) + (spec?.ephemeralContainers ?? [])
        let summary = summary(kind)
        let terminating = metadata.deletionTimestamp != nil
        return KubeResource(
            id: metadata.uid ?? "\(kind.rawValue)/\(namespace ?? "")/\(metadata.name)",
            kind: kind, name: metadata.name, namespace: namespace,
            status: terminating ? "Terminating" : summary.status,
            health: terminating ? .warning : summary.health,
            detail: summary.detail, ready: summary.ready, restarts: summary.restarts, replicas: summary.replicas,
            containers: containers.map(\.name), createdAt: created, lastObservedAt: observed, labels: metadata.labels ?? [:],
            controller: metadata.ownerReferences?.first { $0.controller == true }.map { "\($0.kind)/\($0.name)" },
            nodeName: spec?.nodeName, podIP: status?.podIP, selector: spec?.selector?.query,
            imagesByContainer: containers.reduce(into: [:]) { $0[$1.name] = $1.image },
            phase: status?.phase, version: status?.nodeInfo?.kubeletVersion
        )
    }

    private struct Summary {
        let status: String
        let health: KubeHealth
        var detail = ""
        var ready: String?
        var restarts: Int?
        var replicas: Int?
    }

    private func summary(_ kind: KubeKind) -> Summary {
        let phase = status?.phase ?? "Unknown"
        switch kind {
        case .nodes:
            let ready = condition("Ready")?.status == "True"
            let cordoned = spec?.unschedulable == true
            return Summary(status: !ready ? "NotReady" : cordoned ? "Cordoned" : "Ready",
                           health: !ready ? .failed : cordoned ? .warning : .healthy,
                           detail: joined(status?.nodeInfo?.kubeletVersion, status?.nodeInfo?.architecture))
        case .namespaces:
            return Summary(status: phase, health: phase == "Active" ? .healthy : .warning)
        case .pods:
            return podSummary()
        case .deployments, .statefulsets, .daemonsets, .replicasets, .replicationcontrollers:
            return workloadSummary(kind)
        case .jobs:
            let done = status?.succeeded ?? 0
            let ready = "\(done)/\(spec?.completions ?? 1)"
            if condition("Failed")?.status == "True" { return Summary(status: "Failed", health: .failed, ready: ready) }
            if condition("Complete")?.status == "True" { return Summary(status: "Complete", health: .healthy, ready: ready) }
            if spec?.suspend == true { return Summary(status: "Suspended", health: .neutral, ready: ready) }
            return Summary(status: "In progress", health: .neutral, ready: ready)
        case .cronjobs:
            let paused = spec?.suspend == true
            return Summary(status: paused ? "Suspended" : "Scheduled", health: paused ? .neutral : .healthy,
                           detail: spec?.schedule ?? "")
        case .services:
            let ports = spec?.ports?.map { "\($0.port)/\($0.protocol ?? "TCP")" }.joined(separator: ", ")
            let pending = spec?.type == "LoadBalancer" && addresses.isEmpty
            return Summary(status: pending ? "Pending" : spec?.type ?? "ClusterIP", health: pending ? .warning : .neutral,
                           detail: joined(addresses, spec?.externalName ?? spec?.clusterIP, ports))
        case .ingresses:
            let hosts = spec?.rules?.map { $0.host ?? "*" }.joined(separator: ", ")
            return Summary(status: spec?.ingressClassName ?? "Ingress", health: .neutral, detail: joined(hosts, addresses))
        case .persistentvolumeclaims, .persistentvolumes:
            return Summary(status: phase, health: phase == "Bound" ? .healthy : phase == "Lost" ? .failed : .warning,
                           detail: joined(status?.capacity?["storage"], spec?.storageClassName))
        case .events:
            return Summary(status: reason ?? type ?? "Event", health: type == "Warning" ? .warning : .neutral,
                           detail: message ?? note ?? "")
        default:
            return Summary(status: status?.phase ?? "Created", health: .neutral)
        }
    }

    private func podSummary() -> Summary {
        let containers = status?.containerStatuses ?? []
        let initial = status?.initContainerStatuses ?? []
        let total = spec?.containers?.count ?? containers.count
        let ready = containers.filter { $0.ready == true }.count
        let phase = status?.phase ?? "Unknown"
        let state = podState(phase, containers: initial + containers, ready: total > 0 && ready == total)
        return Summary(status: state.0, health: state.1, detail: joined(spec?.nodeName, status?.podIP),
                       ready: "\(ready)/\(total)", restarts: (containers + initial).reduce(0) { $0 + ($1.restartCount ?? 0) })
    }

    private func podState(_ phase: String, containers: [Status.Container], ready: Bool) -> (String, KubeHealth) {
        if phase == "Succeeded" { return ("Completed", .neutral) }
        if phase == "Failed" { return (status?.reason ?? phase, .failed) }
        // A pod may still have phase Running while its container is crash-looping.
        let reasons = containers.compactMap { $0.state?.waiting?.reason ?? $0.state?.terminated?.reason }
        let failures = ["CrashLoopBackOff", "Error", "OOMKilled", "ErrImagePull", "ImagePullBackOff",
                        "CreateContainerConfigError", "CreateContainerError", "InvalidImageName"]
        if let failure = reasons.first(where: { failures.contains($0) }) { return (failure, .failed) }
        if let reason = reasons.first(where: { $0 != "Completed" }) { return (reason, .warning) }
        if phase == "Running" {
            let isReady = ready && (condition("Ready")?.status ?? "True") == "True"
            return (isReady ? "Running" : "NotReady", isReady ? .healthy : .warning)
        }
        return (status?.reason ?? phase, .warning)
    }

    private func workloadSummary(_ kind: KubeKind) -> Summary {
        let daemon = kind == .daemonsets
        let desired = daemon ? (status?.desiredNumberScheduled ?? 0) : (spec?.replicas ?? 1)
        let ready = (daemon ? status?.numberReady : status?.readyReplicas) ?? 0
        let failed = condition("ReplicaFailure")?.status == "True" || condition("Progressing")?.reason == "ProgressDeadlineExceeded"
        let state: (String, KubeHealth)
        if failed { state = ("Failed", .failed) }
        else if spec?.paused == true { state = ("Paused", .neutral) }
        else if desired == 0 { state = (daemon ? "Unscheduled" : "Scaled down", .neutral) }
        else if ready >= desired { state = ("Ready", .healthy) }
        else { state = ("NotReady", .warning) }
        return Summary(status: state.0, health: state.1, ready: "\(ready)/\(desired)",
                       replicas: kind == .deployments || kind == .statefulsets ? desired : nil)
    }

    private var addresses: String {
        status?.loadBalancer?.ingress?.compactMap { $0.ip ?? $0.hostname }.joined(separator: ", ") ?? ""
    }

    private func joined(_ parts: String?...) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
