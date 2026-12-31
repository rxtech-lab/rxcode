import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct KubernetesSidebar: View {
    @Environment(KubernetesModel.self) private var model
    @Binding var autoRefresh: Bool
    @State private var expanded: Set<Group> = [.workloads, .helm]

    private enum Group: String, CaseIterable {
        case workloads = "Workloads"
        case helm = "Helm"
        case config = "Config"
        case autoscaling = "Autoscaling"
        case network = "Network"
        case gateway = "Gateway API"
        case storage = "Storage"
        case devices = "Device Resources"
        case access = "Access Control"

        var kinds: [KubeKind] {
            switch self {
            case .workloads: KubeKind.workloads
            case .helm: []
            case .config: [
                .configmaps, .secrets, .resourcequotas, .limitranges, .poddisruptionbudgets,
                .priorityclasses, .runtimeclasses, .leases, .mutatingwebhookconfigurations,
                .validatingwebhookconfigurations, .validatingadmissionpolicies, .validatingadmissionpolicybindings
            ]
            case .autoscaling: [.horizontalpodautoscalers, .verticalpodautoscalers]
            case .network: [.services, .endpointslices, .endpoints, .ingresses, .ingressclasses, .networkpolicies]
            case .gateway: [.gatewayclasses, .gateways, .httproutes, .grpcroutes, .referencegrants]
            case .storage: [.persistentvolumeclaims, .persistentvolumes, .storageclasses, .csidrivers, .csinodes, .volumeattachments]
            case .devices: [.deviceclasses, .resourceslices, .resourceclaims, .resourceclaimtemplates]
            case .access: [.serviceaccounts, .roles, .rolebindings, .clusterroles, .clusterrolebindings]
            }
        }
    }

    var body: some View {
        @Bindable var model = model
        List(selection: $model.page) {
            Section("Cluster") {
                link(.overview, "square.grid.2x2")
                link(.applications, "square.stack.3d.up")
                entries([.nodes, .namespaces, .events, .customresourcedefinitions])
            }
            ForEach(Group.allCases, id: \.self) { group in
                Section(isExpanded: Binding(
                    get: { expanded.contains(group) },
                    set: { if $0 { expanded.insert(group) } else { expanded.remove(group) } }
                )) {
                    switch group {
                    case .helm:
                        ForEach(HelmPage.allCases) { page in link(.helm(page), page.icon) }
                    case .workloads:
                        link(.workloads, "chart.bar")
                    case .autoscaling:
                        link(.autoscaling, "gauge.with.dots.needle.50percent", "Dashboard")
                        link(.pendingPods, "clock")
                    default: EmptyView()
                    }
                    entries(group.kinds)
                    if group == .network { link(.portForwarding, "arrow.left.arrow.right") }
                } header: {
                    Text(group.rawValue)
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(ClaudeTheme.sidebarBackground)
        .navigationTitle("Kubernetes")
        .navigationSplitViewColumnWidth(min: 208, ideal: 248, max: 350)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                RemoteRuntimeTargetPicker(
                    selection: model.target,
                    localSubtitle: "Local",
                    remoteSubtitle: "Kubernetes",
                    disabled: model.busy || model.operation != nil
                ) { next in
                    model.selectTarget(next)
                }
                if !RemoteAgents.machines.isEmpty || model.isRemote {
                    ClaudeThemeDivider()
                }
                HStack {
                    KubernetesContextMenu()
                    if !model.isRemote {
                        Button("Add Cluster…", systemImage: "plus") { model.addingCluster = true }
                            .buttonStyle(.borderless).labelStyle(.iconOnly).help("Add Cluster…")
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(ClaudeTheme.sidebarBackground)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                if model.loading {
                    ProgressView().controlSize(.small)
                    Text("Refreshing…")
                } else if let date = model.updatedAt {
                    Image(systemName: model.failures.isEmpty ? "clock" : "exclamationmark.triangle")
                    Text("Updated \(date, style: .time)")
                }
                Spacer()
                Toggle("Auto-refresh every 30 seconds", isOn: $autoRefresh)
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                    .help("Refresh resources and metrics every 30 seconds")
            }
            .font(.caption).foregroundStyle(ClaudeTheme.textSecondary).padding(14)
            .background(ClaudeTheme.sidebarBackground)
        }
        .onChange(of: model.page, initial: true) { _, page in
            switch page {
            case .resources(let kind):
                if let group = Group.allCases.first(where: { $0.kinds.contains(kind) }) { expanded.insert(group) }
            case .helm: expanded.insert(.helm)
            case .workloads: expanded.insert(.workloads)
            case .autoscaling, .pendingPods: expanded.insert(.autoscaling)
            case .portForwarding: expanded.insert(.network)
            default: break
            }
        }
    }

    private func link(_ page: KubernetesModel.Page, _ icon: String, _ title: String? = nil) -> some View {
        Label(title ?? page.title, systemImage: icon)
            .lineLimit(1).help(title ?? page.title)
            .themedListRow(page, selection: model.page)
    }

    private func entries(_ kinds: [KubeKind]) -> some View {
        ForEach(kinds) { kind in link(.resources(kind), kind.icon) }
    }
}
