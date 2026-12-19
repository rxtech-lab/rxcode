import RxCodeCore
import SwiftUI

struct KubernetesTable: View {
    @Environment(KubernetesModel.self) private var model
    let kind: KubeKind
    var pendingOnly = false
    @State private var search = ""

    private var selection: Binding<String?> {
        Binding(get: { model.inspectedResource?.id }, set: { id in
            if let id { model.inspection = .resource(kind, id) }
            else if model.inspectedResource?.kind == kind { model.inspection = nil }
        })
    }

    var body: some View {
        let items = (model.resources[kind] ?? []).filter { item in
            (!pendingOnly || item.phase == "Pending") &&
            (search.isEmpty || item.name.localizedCaseInsensitiveContains(search)
                || item.namespace?.localizedCaseInsensitiveContains(search) == true
                || item.status.localizedCaseInsensitiveContains(search))
        }
        VStack(spacing: 0) {
            HStack {
                TextField("Filter by name, namespace or status", text: $search)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                Spacer()
                Text("\(items.count) \(kind.title)").font(.callout).foregroundStyle(ClaudeTheme.textSecondary)
            }
            .padding(12)
            Divider()
            Table(items, selection: selection) {
                TableColumn("Name") { item in
                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                }.width(min: 130, ideal: 215)
                if kind.isNamespaced {
                    TableColumn("Namespace") { item in
                        Text(item.namespace ?? "—").lineLimit(1)
                    }.width(min: 80, ideal: 110)
                }
                TableColumn("Status") { item in KubernetesStatus(item: item) }
                    .width(min: 90, ideal: 120)
                if KubeKind.workloads.contains(kind) && kind != .cronjobs {
                    TableColumn("Ready") { item in Text(item.ready ?? "—").monospacedDigit() }
                        .width(55)
                }
                if kind == .pods {
                    TableColumn("Restarts") { item in Text("\(item.restarts ?? 0)").monospacedDigit() }
                        .width(65)
                }
                TableColumn("Age") { item in
                    if let created = item.createdAt {
                        Text(created, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                            .lineLimit(1).help(created.formatted())
                    }
                }.width(min: 70, ideal: 95)
                if items.contains(where: { !$0.detail.isEmpty }) && !kind.metadataOnly {
                    TableColumn("Details") { item in Text(item.detail).lineLimit(1).help(item.detail) }
                }
            }
            .scrollContentBackground(.hidden)
            .alternatingRowBackgrounds(.disabled)
            .contextMenu(forSelectionType: String.self) { ids in
                if ids.count == 1, let item = items.first(where: { ids.contains($0.id) }) {
                    Button("Show Inspector", systemImage: "sidebar.right") { model.inspection = .init(item) }
                    KubernetesActions(item: item)
                }
            }
            .overlay {
                if items.isEmpty && !model.loading {
                    ContentUnavailableView(search.isEmpty ? "No \(model.page.title)" : "No Matches", systemImage: kind.icon)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

struct KubernetesApplications: View {
    @Environment(KubernetesModel.self) private var model

    var body: some View {
        let items = model.page.kinds.flatMap { model.resources[$0] ?? [] }.filter { $0.application != nil }
        let groups = Dictionary(grouping: items) { "\($0.namespace ?? "default") / \($0.application ?? "")" }
        List {
            ForEach(groups.keys.sorted(), id: \.self) { app in
                Section(app) {
                    ForEach(groups[app] ?? []) { item in
                        KubernetesResourceRow(item: item)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .overlay {
            if items.isEmpty && !model.loading {
                ContentUnavailableView("No Labeled Applications", systemImage: "square.stack.3d.up",
                    description: Text("Applications are grouped by namespace and the app.kubernetes.io/part-of, app.kubernetes.io/name or app labels."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct KubernetesResourceRow: View {
    @Environment(KubernetesModel.self) private var model
    let item: KubeResource

    var body: some View {
        Button {
            model.inspection = .init(item)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.kind.icon).foregroundStyle(ClaudeTheme.accentText).frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    Text(item.kind == .events ? item.detail : [item.namespace, item.kind.title].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(ClaudeTheme.textSecondary).lineLimit(1)
                }
                Spacer()
                if let ready = item.ready { Text(ready).monospacedDigit().foregroundStyle(ClaudeTheme.textSecondary) }
                KubernetesStatus(item: item)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(ClaudeTheme.textTertiary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { KubernetesActions(item: item) }
    }
}
