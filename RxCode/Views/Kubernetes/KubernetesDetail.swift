import RxCodeCore
import SwiftUI

struct KubernetesDetail: View {
    @Environment(KubernetesModel.self) private var model
    let expanded: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !expanded {
                header
                Divider()
            }
            if let context = model.context, let inspection = model.inspection {
                switch inspection {
                case .cluster:
                    cluster(context)
                case .resource(let kind, _):
                    if let item = model.inspectedResource {
                        resource(item, context: context)
                    } else {
                        ContentUnavailableView("Resource Unavailable", systemImage: kind.icon,
                            description: Text(model.failures[kind] ?? "This resource is no longer in the current list."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ClaudeTheme.background)
        .appThemeForeground()
    }

    private var header: some View {
        HStack(spacing: 10) {
            let item = model.inspectedResource
            Image(systemName: item?.kind.icon ?? "helm")
                .font(.title2).foregroundStyle(ClaudeTheme.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text(item?.kind.title ?? "Cluster").font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                Text(item?.name ?? model.context ?? "Details")
                    .font(.headline).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if let item, model.canMutate, item.status != "Terminating",
               [.pods, .deployments, .statefulsets, .daemonsets].contains(item.kind) {
                Menu("Actions", systemImage: "ellipsis.circle") { KubernetesActions(item: item) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .labelStyle(.iconOnly).help("Resource actions")
            }
            Button("Expand Details", systemImage: "arrow.up.left.and.arrow.down.right") { model.expanded = true }
                .help("Open details in a sheet")
            Button("Close Inspector", systemImage: "xmark") { model.inspection = nil }
                .help("Close inspector")
        }
        .buttonStyle(.borderless).labelStyle(.iconOnly).padding(14)
    }

    private func cluster(_ context: String) -> some View {
        let nodes = model.resources[.nodes]
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                KubernetesMetrics(target: .cluster)
                Divider()
                properties {
                    if model.isRemote { field("Runtime", model.targetName) }
                    field("Context", context)
                    field("Namespace filter", model.namespace ?? "All namespaces")
                    if let namespaces = model.resources[.namespaces] {
                        field("Namespaces", String(namespaces.count))
                    }
                    if let nodes {
                        field("Ready nodes", "\(nodes.filter { $0.health == .healthy }.count) of \(nodes.count)")
                        let versions = Set(nodes.compactMap(\.version)).sorted()
                        if !versions.isEmpty { field("Kubelet", versions.joined(separator: ", ")) }
                    }
                }
                Divider()
                Text("Nodes").font(.headline)
                if let error = model.failures[.nodes] {
                    Text(error).foregroundStyle(ClaudeTheme.textSecondary)
                } else if let nodes {
                    if nodes.isEmpty { Text("No nodes found.").foregroundStyle(ClaudeTheme.textSecondary) }
                    ForEach(nodes) { item in
                        if expanded {
                            HStack {
                                Text(item.name).textSelection(.enabled)
                                Spacer()
                                KubernetesStatus(item: item)
                            }
                        } else {
                            KubernetesResourceRow(item: item)
                        }
                    }
                } else {
                    ProgressView("Loading nodes…").controlSize(.small)
                }
            }.padding(16)
        }
    }

    @ViewBuilder private func resource(_ item: KubeResource, context: String) -> some View {
        @Bindable var model = model
        if item.kind != .secrets {
            Picker("Resource details", selection: $model.detailPanel) {
                Text("Overview").tag(KubernetesModel.DetailPanel.overview)
                Text("Describe").tag(KubernetesModel.DetailPanel.describe)
                if item.kind == .pods { Text("Logs").tag(KubernetesModel.DetailPanel.logs) }
            }
            .pickerStyle(.segmented).labelsHidden().padding(12)
        }
        switch model.detailPanel {
        case .overview:
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if item.hasMetrics {
                        KubernetesMetrics(target: .init(item))
                        Divider()
                    }
                    Text("Properties").font(.headline)
                    properties {
                        field("Name", item.name)
                        if model.isRemote { field("Runtime", model.targetName) }
                        field("Context", context)
                        if let namespace = item.namespace { field("Namespace", namespace) }
                        GridRow {
                            Text("Status")
                            KubernetesStatus(item: item)
                        }
                        if let ready = item.ready { field(item.kind == .jobs ? "Completions" : "Ready", ready) }
                        if let restarts = item.restarts { field("Restarts", String(restarts)) }
                        if let created = item.createdAt { field("Created", created.formatted()) }
                        if let observed = item.lastObservedAt, observed != item.createdAt {
                            field("Last seen", observed.formatted())
                        }
                        if let owner = item.controller { field("Owner", owner) }
                        if let selector = item.selector { field("Selector", selector) }
                        if let node = item.nodeName { field("Node", node) }
                        if let ip = item.podIP { field("Pod IP", ip) }
                        if !item.detail.isEmpty, item.kind != .pods {
                            field(item.kind == .events ? "Message" : "Details", item.detail)
                        }
                        field("UID", item.id)
                    }
                    if !item.containers.isEmpty {
                        Divider()
                        Text("Containers").font(.headline)
                        ForEach(item.containers, id: \.self) { name in
                            VStack(alignment: .leading, spacing: 4) {
                                Label(name, systemImage: "shippingbox")
                                if let image = item.imagesByContainer[name] {
                                    Text(image).font(.callout.monospaced()).foregroundStyle(ClaudeTheme.textSecondary)
                                }
                            }.textSelection(.enabled)
                        }
                    }
                    if !item.labels.isEmpty {
                        Divider()
                        Text("Labels").font(.headline)
                        properties {
                            ForEach(item.labels.keys.sorted(), id: \.self) { key in
                                field(key, item.labels[key] ?? "")
                            }
                        }
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
        case .describe, .logs:
            if expanded == model.expanded {
                KubernetesOutput(item: item, context: context, logs: model.detailPanel == .logs)
                    .id(model.detailPanel)
            }
        }
    }

    private func properties(@ViewBuilder _ rows: () -> some View) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 10, content: rows)
            .textSelection(.enabled)
    }

    private func field(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(ClaudeTheme.textSecondary)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Only fetch raw output after the user explicitly opens Describe or Logs.
private struct KubernetesOutput: View {
    @Environment(KubernetesModel.self) private var model
    let item: KubeResource
    let context: String
    let logs: Bool
    @State private var selection: String?
    @State private var output: String?
    @State private var error: String?
    @State private var refresh = 0

    private var container: String? {
        if let selection, item.containers.contains(selection) { return selection }
        return item.containers.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if logs {
                    if let container {
                        Picker("Container", selection: Binding(get: { container }, set: { selection = $0 })) {
                            ForEach(item.containers, id: \.self) { Text($0).tag($0) }
                        }
                        .frame(maxWidth: 320)
                    }
                    Spacer()
                    Text("Last 200 lines · Up to 256 KiB").foregroundStyle(ClaudeTheme.textSecondary)
                } else {
                    Label("kubectl describe", systemImage: "terminal").foregroundStyle(ClaudeTheme.textSecondary)
                    Spacer()
                }
                Button("Reload", systemImage: "arrow.clockwise") { refresh += 1 }
                    .labelStyle(.iconOnly).help("Reload output")
            }
            .padding(.horizontal).padding(.vertical, 10)
            Divider()
            Group {
                if let error {
                    ContentUnavailableView("Couldn’t Load Output", systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                } else if let output {
                    if output.isEmpty {
                        ContentUnavailableView(logs ? "No Logs" : "No Output", systemImage: "terminal")
                    } else {
                        ScrollView([.horizontal, .vertical]) {
                            Text(verbatim: output)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .padding()
                        }
                    }
                } else {
                    ProgressView(logs ? "Loading logs…" : "Loading description…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: refresh) {
                output = nil
                error = nil
                do {
                    let text: String
                    if logs {
                        text = try await model.client.logs(item, context: context, container: container)
                    } else {
                        text = try await model.client.describe(item, context: context)
                    }
                    guard !Task.isCancelled, model.context == context else { return }
                    output = text
                } catch {
                    guard !Task.isCancelled, model.context == context else { return }
                    self.error = error.localizedDescription
                }
            }
            .id(container)
        }
    }
}
