import Foundation
import Observation
import RuntimeProtocol
import RxCodeChatKit

/// The menu extra shares the context with the window, but only the window loads cluster resources.
@MainActor @Observable
final class KubernetesModel {
    enum Page: Hashable {
        case overview, applications, workloads, pendingPods, autoscaling, portForwarding
        case helm(HelmPage)
        case resources(KubeKind)

        var title: String {
            switch self {
            case .overview: "Overview"
            case .applications: "Applications"
            case .workloads: "Workload Overview"
            case .pendingPods: "Pending Pods"
            case .portForwarding: "Port Forwarding"
            case .autoscaling: "Autoscaling"
            case .helm(let page): page.title
            case .resources(let kind): kind.title
            }
        }

        var kinds: [KubeKind] {
            switch self {
            case .overview: [.nodes, .pods, .deployments, .services, .events]
            case .workloads: KubeKind.workloads
            case .applications: [.deployments, .statefulsets, .daemonsets, .services, .pods]
            case .pendingPods: [.pods]
            case .portForwarding: [.pods, .services]
            case .autoscaling: [.horizontalpodautoscalers, .pods, .deployments]
            case .helm: []
            case .resources(let kind): [kind]
            }
        }

        var supportsNamespace: Bool {
            if case .helm(let page) = self { return page.supportsNamespace }
            return kinds.contains(where: \.isNamespaced)
        }
    }

    struct Query: Equatable {
        let target: RemoteRuntimeTarget
        let context: String?
        let namespace: String?
        let page: Page
        let revision: Int
    }

    struct Operation: Identifiable {
        let id = UUID()
        let context: String
        let resource: KubeResource
        let action: KubeAction

        func accepts(_ submission: KubeAction) -> Bool {
            switch (action, submission) {
            case (.scale(let current), .scale(let desired)):
                current != desired && (0...Int(Int32.max)).contains(desired)
            case (.restart, .restart), (.delete, .delete):
                true
            default:
                false
            }
        }
    }

    private let localClient: any KubernetesClient
    private let remoteClientFactory: @Sendable (String) -> any KubernetesClient
    private let remoteHelmFactory: @Sendable (String, @escaping @Sendable () async throws -> String?) -> Helm
    private let remoteAvailability: @MainActor (RemoteRuntimeTarget) async -> String?
    private let remoteMutateCheck: @MainActor (String) -> Bool
    let forwards = KubeForwards()
    private(set) var target: RemoteRuntimeTarget = .local
    private var selectedRemoteContext: String?
    private(set) var config: KubeConfig?
    private(set) var configError: String?
    private(set) var switchingTo: String?
    private(set) var switchError: String?
    private var configRequest = UUID()
    private var listRequest = UUID()
    private var revision = 0

    var client: any KubernetesClient {
        switch target {
        case .local: localClient
        case .remote(let machineID): remoteClientFactory(machineID)
        }
    }

    var helm: Helm {
        switch target {
        case .local:
            return Helm()
        case .remote(let machineID):
            let activeClient = client
            return remoteHelmFactory(machineID) { try await activeClient.config().current }
        }
    }

    var isRemote: Bool { target.isRemote }
    var targetName: String { target.displayName }

    /// Remote mutations (scale, restart, delete, server context switch) require `.maintenance`.
    var canMutate: Bool {
        guard case .remote(let machineID) = target else { return true }
        return remoteMutateCheck(machineID)
    }

    var page: Page = .overview {
        didSet { if oldValue != page { resetBrowser() } }
    }
    var namespace: String? {
        didSet { if oldValue != namespace { resetBrowser() } }
    }
    enum Inspection: Hashable {
        case cluster
        case resource(KubeKind, String)

        init(_ item: KubeResource) { self = .resource(item.kind, item.id) }
    }

    var inspection: Inspection? {
        didSet {
            if oldValue != inspection {
                expanded = false
                detailPanel = .overview
            }
        }
    }
    enum DetailPanel { case overview, describe, logs }
    var detailPanel = DetailPanel.overview
    var expanded = false
    var addingCluster = false

    var inspectedResource: KubeResource? {
        guard case .resource(let kind, let id) = inspection else { return nil }
        return resources[kind]?.first { $0.id == id }
    }

    private(set) var history: [Inspection: [KubeSample]] = [:]
    private(set) var metricFailures: [Inspection: String] = [:]

    var metricTargets: [Inspection] {
        var targets: [Inspection] = page == .overview || inspection == .cluster ? [.cluster] : []
        if let inspection, let item = inspectedResource, item.hasMetrics { targets.append(inspection) }
        return targets
    }

    /// Keep refreshing nodes after drilling into one from the cluster inspector.
    var nodeInspectionQuery: Query? {
        guard !page.kinds.contains(.nodes) else { return nil }
        switch inspection {
        case .cluster, .resource(.nodes, _): return query
        default: return nil
        }
    }

    func loadClusterNodes(_ request: Query) async {
        guard !Task.isCancelled, let context = request.context, request == nodeInspectionQuery else { return }
        do {
            let nodes = try await client.list(.nodes, context: context, namespace: nil)
            guard !Task.isCancelled, request == nodeInspectionQuery else { return }
            resources[.nodes] = nodes
            failures[.nodes] = nil
        } catch {
            guard !Task.isCancelled, request == nodeInspectionQuery else { return }
            resources[.nodes] = nil
            failures[.nodes] = error.localizedDescription
        }
    }

    func sample(_ target: Inspection, context: String) async {
        let activeTarget = self.target
        guard self.context == context, metricTargets.contains(target) else { return }
        let item = target == .cluster ? nil : inspectedResource
        do {
            let value = try await client.metrics(context: context, resource: item)
            guard !Task.isCancelled, self.target == activeTarget, self.context == context, metricTargets.contains(target) else { return }
            let cutoff = value.time.addingTimeInterval(-3600)
            history = history.filter { ($0.value.last?.time ?? .distantPast) >= cutoff }
            history[target, default: []].removeAll { $0.time < cutoff }
            history[target, default: []].append(value)
            metricFailures[target] = nil
        } catch {
            guard !Task.isCancelled, self.target == activeTarget, self.context == context, metricTargets.contains(target) else { return }
            metricFailures[target] = "Metrics unavailable. Check access to the Kubernetes Metrics API."
        }
    }
    var operation: Operation?
    private(set) var resources: [KubeKind: [KubeResource]] = [:]
    private(set) var failures: [KubeKind: String] = [:]
    private(set) var loading = false
    private(set) var updatedAt: Date?
    private(set) var working: String?
    var notice: String?
    var actionError: String?

    init(
        client: any KubernetesClient = Kubectl(),
        remoteClientFactory: @escaping @Sendable (String) -> any KubernetesClient = { RemoteKubectl(machineID: $0) },
        remoteHelmFactory: @escaping @Sendable (String, @escaping @Sendable () async throws -> String?) -> Helm = {
            RemoteHelm.make(machineID: $0, currentContext: $1)
        },
        remoteAvailability: @escaping @MainActor (RemoteRuntimeTarget) async -> String? = { target in
            if case .remote(let machineID) = target, RemoteAgents.status(for: machineID) == nil {
                try? await RemoteAgents.refreshMachine(machineID)
            }
            return target.availabilityError(for: .kubernetes, featureName: "Kubernetes clusters")
        },
        remoteMutateCheck: @escaping @MainActor (String) -> Bool = {
            RemoteAgents.status(for: $0)?.permissions.contains(.maintenance) == true
        }
    ) {
        self.localClient = client
        self.remoteClientFactory = remoteClientFactory
        self.remoteHelmFactory = remoteHelmFactory
        self.remoteAvailability = remoteAvailability
        self.remoteMutateCheck = remoteMutateCheck
    }

    var context: String? {
        if isRemote, let selectedRemoteContext, config?.contexts.contains(selectedRemoteContext) == true {
            return selectedRemoteContext
        }
        return config?.current ?? (isRemote ? config?.contexts.first : nil)
    }
    var query: Query { Query(target: target, context: context, namespace: namespace, page: page, revision: revision) }
    var busy: Bool { switchingTo != nil || working != nil }

    func selectTarget(_ next: RemoteRuntimeTarget) {
        guard next != target else { return }
        configRequest = UUID()
        listRequest = UUID()
        target = next
        selectedRemoteContext = nil
        switchingTo = nil
        switchError = nil
        config = nil
        configError = nil
        forwards.stopAll()
        history = [:]
        metricFailures = [:]
        namespace = nil
        resetBrowser()
        resources = [:]
        failures = [:]
        notice = nil
        actionError = nil
        Task { await refreshContexts() }
    }

    func refreshContexts() async {
        guard !busy else { return }
        let request = UUID()
        let activeTarget = target
        configRequest = request
        do {
            if activeTarget.isRemote, let issue = await remoteAvailability(activeTarget) {
                guard request == configRequest, target == activeTarget, !Task.isCancelled else { return }
                updateConfig(nil)
                configError = issue
                return
            }
            let value = try await client.config()
            guard request == configRequest, target == activeTarget, !Task.isCancelled else { return }
            updateConfig(value)
        } catch {
            guard request == configRequest, target == activeTarget, !Task.isCancelled else { return }
            updateConfig(nil)
            configError = error.localizedDescription
        }
    }

    func switchContext(to name: String) async {
        guard !busy, operation == nil, name != context, config?.contexts.contains(name) == true else { return }
        if isRemote && !canMutate {
            // Read-only remote access lets users browse any configured context without writing remote kubeconfig.
            let previous = context
            selectedRemoteContext = name
            if previous != name {
                history = [:]
                metricFailures = [:]
                namespace = nil
                resetBrowser()
                resources = [:]
                failures = [:]
                notice = nil
                actionError = nil
            }
            return
        }
        configRequest = UUID()
        let activeTarget = target
        switchingTo = name
        switchError = nil
        notice = nil
        defer { switchingTo = nil }
        var failure: String?
        do {
            try await client.useContext(name)
        } catch {
            failure = error.localizedDescription
        }
        // Read back kubectl's selection even on failure (e.g. a timeout after writing).
        do {
            let value = try await client.config()
            guard target == activeTarget else { return }
            if isRemote { selectedRemoteContext = value.current == name ? name : selectedRemoteContext }
            updateConfig(value)
            if value.current != name {
                switchError = failure ?? "kubectl did not select \(name). Check your kubeconfig and try again."
            }
        } catch {
            guard target == activeTarget else { return }
            updateConfig(nil)
            configError = error.localizedDescription
        }
    }

    private func updateConfig(_ value: KubeConfig?) {
        let previous = context
        config = value
        if let selectedRemoteContext, value?.contexts.contains(selectedRemoteContext) != true {
            self.selectedRemoteContext = nil
        }
        if context != previous {
            forwards.stopAll()
            history = [:]
            metricFailures = [:]
            namespace = nil
            resetBrowser()
            resources = [:]
            failures = [:]
            notice = nil
            actionError = nil
        }
        configError = nil
        switchError = nil
    }

    private func resetBrowser() {
        operation = nil
        inspection = nil
        loading = false
        updatedAt = nil
        resources = resources.filter { $0.key == .namespaces }
        failures = failures.filter { $0.key == .namespaces }
        revision += 1
    }

    func refresh() async {
        guard !busy else { return }
        let previous = context
        await refreshContexts()
        if !Task.isCancelled, previous == context { revision += 1 }
    }

    /// Separate requests let users with restricted roles see every kind they can access.
    func load(_ request: Query) async {
        guard !Task.isCancelled, let context = request.context, query == request else { return }
        // Reopening the window can start another load for the same query.
        let id = UUID()
        listRequest = id
        loading = true
        defer { if listRequest == id { loading = false } }
        let client = client
        var kinds = request.page.kinds
        if request.page.supportsNamespace && !kinds.contains(.namespaces) { kinds.append(.namespaces) }
        await withTaskGroup(of: (KubeKind, Result<[KubeResource], Error>).self) { group in
            for kind in kinds {
                group.addTask {
                    do {
                        let items = try await client.list(kind, context: context,
                                                          namespace: kind.isNamespaced ? request.namespace : nil)
                        return (kind, .success(items))
                    } catch {
                        return (kind, .failure(error))
                    }
                }
            }
            for await (kind, result) in group {
                guard !Task.isCancelled, listRequest == id, request == query else {
                    group.cancelAll()
                    return
                }
                switch result {
                case .success(let items):
                    resources[kind] = items
                    failures[kind] = nil
                case .failure(let error):
                    resources[kind] = nil
                    failures[kind] = error.localizedDescription
                }
            }
        }
        guard !Task.isCancelled, listRequest == id, request == query else { return }
        updatedAt = Date()
    }

    func prepare(_ action: KubeAction, for resource: KubeResource) {
        guard canMutate, let context, !busy, operation == nil, resource.status != "Terminating",
              resources[resource.kind]?.contains(resource) == true else { return }
        switch (action, resource.kind) {
        case (.scale(let current), .deployments), (.scale(let current), .statefulsets):
            guard current == resource.replicas else { return }
        case (.restart, .deployments), (.restart, .statefulsets), (.restart, .daemonsets), (.delete, .pods), (.delete, .deployments):
            break
        default:
            return
        }
        operation = Operation(context: context, resource: resource, action: action)
    }

    func perform(_ target: Operation, action: KubeAction) async {
        guard !busy, target.id == operation?.id, target.context == context else { return }
        operation = nil
        guard target.accepts(action), resources[target.resource.kind]?.contains(target.resource) == true else {
            actionError = "The action or resource changed. Review the resource and try again."
            return
        }
        configRequest = UUID()
        notice = nil
        actionError = nil
        working = action.progressTitle
        defer { working = nil }
        do {
            try await client.perform(action, on: target.resource, context: target.context)
            notice = action.successTitle + " · " + target.resource.name
            inspection = nil
            revision += 1
        } catch {
            actionError = error.localizedDescription
        }
    }
}
