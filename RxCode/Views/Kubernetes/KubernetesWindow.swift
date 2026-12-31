import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct KubernetesWindow: View {
    static let id = "kubernetes-window"

    @Environment(KubernetesModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var autoRefresh = true
    @State private var customNamespace = ""
    @State private var enteringNamespace = false
    @State private var preferredInspectorWidth: CGFloat = 410
    @GestureState private var resizeTranslation: CGFloat = 0

    var body: some View {
        @Bindable var model = model
        let query = model.query
        let nodeQuery = model.nodeInspectionQuery
        NavigationSplitView {
            KubernetesSidebar(autoRefresh: $autoRefresh)
        } detail: {
            // Keep inspector resizing inside the detail column so presenting it
            // never moves the navigation sidebar or its toolbar.
            GeometryReader { geometry in
                let available = geometry.size.width
                let width = inspectorWidth(preferredInspectorWidth, available: available)
                HStack(spacing: 0) {
                    content
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .clipped()
                    if let inspection = model.inspection {
                        KubernetesDetail(expanded: false)
                            .id(inspection)
                            .frame(width: inspectorWidth(width - resizeTranslation, available: available))
                            .overlay(alignment: .leading) {
                                resizeHandle(width: width, available: available)
                            }
                    }
                }
            }
            .background(ClaudeTheme.background)
            .navigationTitle(model.page.title)
            .navigationSubtitle(
                model.isRemote
                    ? "\(model.targetName) · \(model.context ?? "No context selected")"
                    : (model.context ?? "No context selected")
            )
            .toolbar { browserToolbar }
        }
        .accessibilityIdentifier(Self.id)
        .sheet(isPresented: $model.addingCluster) { KubernetesAddClusterSheet() }
        .sheet(isPresented: $model.expanded) {
            NavigationStack {
                KubernetesDetail(expanded: true)
                    .navigationTitle(model.inspectedResource?.name ?? model.context ?? "Cluster")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { model.expanded = false }
                        }
                    }
            }
            .frame(minWidth: 650, idealWidth: 820, maxWidth: .infinity, minHeight: 520, idealHeight: 690, maxHeight: .infinity)
            .appThemeForeground()
        }
        .onDisappear { model.forwards.stopAll() }
        .disabled(model.busy)
        .overlay(alignment: .bottom) { activity }
        .sheet(item: $model.operation) { operation in
            KubernetesActionSheet(operation: operation)
        }
        .alert("Kubernetes Action Failed", isPresented: Binding(
            get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } }
        )) { Button("OK") { model.actionError = nil } } message: {
            Text(model.actionError ?? "")
        }
        .alert("Filter by Namespace", isPresented: $enteringNamespace) {
            TextField("Namespace", text: $customNamespace)
            Button("Cancel", role: .cancel) {}
            Button("Filter") { model.namespace = customNamespace }
                .disabled(!customNamespace.isValidNamespace)
        } message: {
            Text("Enter a namespace name if you only have access to specific namespaces.")
        }
        .task(id: phase) {
            if phase != .background { await model.refreshContexts() }
        }
        .task(id: phase) {
            if phase != .background { await RemoteAgents.refresh() }
        }
        .task(id: query) { await model.load(query) }
        .task(id: nodeQuery) {
            if let nodeQuery { await model.loadClusterNodes(nodeQuery) }
        }
        .task(id: MetricsRequest(query: query, targets: model.metricTargets)) {
            guard let context = query.context else { return }
            for target in model.metricTargets.reversed() {
                guard !Task.isCancelled else { return }
                await model.sample(target, context: context)
            }
        }
        .task(id: autoRefresh && phase == .active) {
            guard autoRefresh, phase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
                if !model.loading, !model.busy, model.operation == nil, !model.addingCluster, model.context != nil {
                    await model.refresh()
                }
            }
        }
    }

    private func inspectorWidth(_ proposed: CGFloat, available: CGFloat) -> CGFloat {
        // Keep the filter and resource names usable at the minimum window size.
        let maximum = min(640, max(335, available - 360))
        return min(maximum, max(335, proposed))
    }

    private func resizeHandle(width: CGFloat, available: CGFloat) -> some View {
        Rectangle()
            .fill(.separator)
            .frame(width: 1)
            .frame(width: 8)
            .contentShape(Rectangle())
            .offset(x: -4)
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($resizeTranslation) { value, translation, _ in
                        translation = value.translation.width
                    }
                    .onEnded { value in
                        preferredInspectorWidth = inspectorWidth(width - value.translation.width, available: available)
                    }
            )
    }

    private struct MetricsRequest: Equatable {
        let query: KubernetesModel.Query
        let targets: [KubernetesModel.Inspection]
    }

    @ToolbarContentBuilder private var browserToolbar: some ToolbarContent {
        if model.context != nil {
            ToolbarItem {
                Button("Cluster Details", systemImage: "info.circle") { model.inspection = .cluster }
                    .help("Inspect the current cluster")
            }
        }
        if model.page.supportsNamespace, model.context != nil {
            ToolbarItem {
                @Bindable var model = model
                let namespaces = model.resources[.namespaces] ?? []
                Menu {
                    Picker("Namespace", selection: $model.namespace) {
                        Text("All Namespaces").tag(String?.none)
                        Divider()
                        if let selected = model.namespace, !namespaces.contains(where: { $0.name == selected }) {
                            Text(selected).tag(selected)
                        }
                        ForEach(namespaces) { namespace in
                            Text(namespace.name).tag(namespace.name)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Divider()
                    Button("Enter Namespace…") {
                        customNamespace = model.namespace ?? ""
                        enteringNamespace = true
                    }
                } label: {
                    Label(model.namespace ?? "All Namespaces", systemImage: "square.stack.3d.up")
                        .lineLimit(1).truncationMode(.middle)
                }
                .labelStyle(.titleAndIcon)
                .help("Filter namespaced resources")
            }
        }
        ToolbarItem {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                .keyboardShortcut("r").disabled(model.loading)
        }
    }

    @ViewBuilder private var content: some View {
        if case .helm(let page) = model.page {
            KubernetesHelmBrowser(page: page).id(page)
        } else if let error = model.configError {
            unavailable("Cannot Read Kubernetes Contexts", error)
        } else if model.config == nil {
            ProgressView("Reading kubeconfig…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.context == nil {
            let empty = model.config?.contexts.isEmpty == true
            unavailable(empty ? "No Kubernetes Contexts" : "Choose a Context",
                        empty
                            ? (model.isRemote
                                ? "Configure a kubeconfig on \(model.targetName) to browse its clusters."
                                : "Add a cluster by choosing a trusted kubeconfig file.")
                            : "Choose a context in the sidebar to browse its resources.")
        } else if model.page == .portForwarding {
            KubernetesPortForwarding()
        } else if model.page.kinds.allSatisfy({ model.failures[$0] != nil }) {
            unavailable("Couldn’t Load \(model.page.title)", model.failures[model.page.kinds[0]] ?? "")
        } else if model.updatedAt == nil && model.page.kinds.allSatisfy({ model.resources[$0] == nil }) {
            ProgressView("Loading \(model.page.title)…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch model.page {
            case .overview, .workloads, .autoscaling: KubernetesOverview()
            case .applications: KubernetesApplications()
            case .pendingPods: KubernetesTable(kind: .pods, pendingOnly: true)
            case .portForwarding, .helm: EmptyView()
            case .resources(let kind): KubernetesTable(kind: kind).id(kind)
            }
        }
    }

    private func unavailable(_ title: String, _ reason: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "network.slash")
        } description: {
            Text(reason).textSelection(.enabled)
        } actions: {
            if !model.isRemote {
                Button("Add Cluster…") { model.addingCluster = true }
            }
            Button("Refresh") { Task { await model.refresh() } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var activity: some View {
        let progress = model.working ?? model.switchingTo.map { "Switching to \($0)…" }
        if let message = progress ?? model.notice {
            HStack {
                if progress != nil { ProgressView().controlSize(.small) }
                else { Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess) }
                Text(message).lineLimit(2)
            }
            .padding().glassEffect().padding()
            .task(id: model.notice) {
                guard model.notice != nil else { return }
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { model.notice = nil }
            }
        }
    }
}

private extension String {
    var isValidNamespace: Bool {
        count <= 63 && wholeMatch(of: /[a-z0-9](?:[-a-z0-9]*[a-z0-9])?/) != nil
    }
}

extension KubeKind {
    var icon: String {
        switch self {
        case .nodes: "server.rack"
        case .namespaces: "square.stack.3d.up"
        case .pods: "cube"
        case .deployments: "square.3.layers.3d"
        case .statefulsets: "square.stack"
        case .daemonsets: "point.3.connected.trianglepath.dotted"
        case .jobs: "checklist"
        case .cronjobs: "clock.arrow.circlepath"
        case .services: "network"
        case .ingresses: "arrow.down.right.and.arrow.up.left"
        case .persistentvolumeclaims: "externaldrive"
        case .events: "waveform.path.ecg"
        case .replicasets, .replicationcontrollers: "square.on.square"
        case .configmaps, .resourcequotas, .limitranges: "slider.horizontal.3"
        case .secrets: "key"
        case .serviceaccounts: "person.crop.circle"
        case .roles, .clusterroles, .rolebindings, .clusterrolebindings: "person.badge.key"
        case .networkpolicies, .endpointslices, .endpoints, .ingressclasses: "network"
        case .gatewayclasses, .gateways, .httproutes, .grpcroutes, .referencegrants: "arrow.triangle.branch"
        case .persistentvolumes, .storageclasses, .csidrivers, .csinodes, .volumeattachments: "externaldrive"
        case .horizontalpodautoscalers, .verticalpodautoscalers: "chart.line.uptrend.xyaxis"
        case .deviceclasses, .resourceslices, .resourceclaims, .resourceclaimtemplates: "cpu"
        case .customresourcedefinitions: "puzzlepiece.extension"
        default: "doc.text"
        }
    }
}

extension KubeHealth {
    var color: Color {
        switch self {
        case .healthy: ClaudeTheme.statusSuccess
        case .warning: ClaudeTheme.statusWarning
        case .failed: ClaudeTheme.statusError
        case .neutral: ClaudeTheme.textTertiary
        }
    }
}

struct KubernetesStatus: View {
    let item: KubeResource
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(item.health.color).frame(width: 7, height: 7)
            Text(item.status).lineLimit(1)
        }.help(item.status)
    }
}
