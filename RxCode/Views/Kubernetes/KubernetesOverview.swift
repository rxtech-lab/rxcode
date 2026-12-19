import Charts
import RxCodeCore
import SwiftUI

struct KubernetesOverview: View {
    @Environment(KubernetesModel.self) private var model

    private var pods: [KubeResource] { model.resources[.pods] ?? [] }

    private var attention: [KubeResource] {
        model.page.kinds.filter { $0 != .events }.flatMap { model.resources[$0] ?? [] }
            .filter { $0.health == .failed || $0.health == .warning }
            .sorted { ($0.health == .failed ? 0 : 1, $0.name) < ($1.health == .failed ? 0 : 1, $1.name) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                let kinds = model.page.kinds.filter { $0 != .events }
                ViewThatFits(in: .horizontal) {
                    tiles(kinds, columns: min(4, kinds.count))
                    tiles(kinds, columns: 2)
                    tiles(kinds, columns: 1)
                }
                if model.page == .overview {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 14) {
                            KubernetesMetrics(target: .cluster).frame(minWidth: 330).overviewPanel()
                            podHealth.frame(minWidth: 225, maxHeight: .infinity, alignment: .top).overviewPanel()
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        VStack(spacing: 14) {
                            KubernetesMetrics(target: .cluster).overviewPanel()
                            podHealth.overviewPanel()
                        }
                    }
                } else {
                    podHealth.overviewPanel()
                }
                if model.page == .autoscaling {
                    Button("Pending Pods (\(pods.filter { $0.phase == "Pending" }.count))") {
                        model.page = .pendingPods
                    }
                }
                let problems = attention
                if !problems.isEmpty {
                    resourceSection("Needs attention", items: problems, kind: nil)
                }
                if model.page != .workloads {
                    resourceSection("Deployments", items: model.resources[.deployments] ?? [], kind: .deployments)
                }
                if model.page == .overview {
                    resourceSection("Recent events", items: model.resources[.events] ?? [], kind: .events)
                }
            }
            .padding(20)
            .frame(maxWidth: 1440)
            .frame(maxWidth: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "helm").font(.system(size: 29)).foregroundStyle(ClaudeTheme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.context ?? "").font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .help(model.context ?? "")
                let versions = Set((model.resources[.nodes] ?? []).compactMap(\.version)).sorted()
                Text(([model.namespace ?? "All namespaces"] + versions).joined(separator: "  ·  "))
                    .foregroundStyle(ClaudeTheme.textSecondary).lineLimit(1)
            }
            Spacer()
            Button("Cluster Details", systemImage: "sidebar.right") { model.inspection = .cluster }
                .fixedSize()
        }
    }

    private func tiles(_ kinds: [KubeKind], columns: Int) -> some View {
        let column = GridItem(.flexible(), spacing: 12)
        return LazyVGrid(columns: Array(repeating: column, count: columns), spacing: 12) {
            ForEach(kinds) { kind in resourceTile(kind) }
        }
        .frame(minWidth: CGFloat(columns * 160 - 12))
    }

    private func resourceTile(_ kind: KubeKind) -> some View {
        Button {
            model.page = .resources(kind)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(kind.title, systemImage: kind.icon).font(.callout.weight(.medium)).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption2)
                }.foregroundStyle(ClaudeTheme.textSecondary)
                if let items = model.resources[kind] {
                    HStack(alignment: .firstTextBaseline) {
                        Text(items.count, format: .number).font(.title.weight(.semibold)).monospacedDigit()
                        Spacer()
                        let warnings = items.filter { $0.health == .failed || $0.health == .warning }.count
                        if warnings > 0 {
                            Label("\(warnings)", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(ClaudeTheme.statusWarning)
                        } else if !items.isEmpty && items.allSatisfy({ $0.health == .healthy }) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
                        }
                    }
                } else {
                    Text(model.failures[kind] == nil ? "Loading…" : "Unavailable")
                        .frame(height: 27).help(model.failures[kind] ?? "")
                }
            }
            .padding(14)
            .claudeCard()
        }
        .buttonStyle(.plain)
    }

    private var podHealth: some View {
        let states = KubeHealth.allCases.map { state in (state, pods.filter { $0.health == state }.count) }
        return VStack(alignment: .leading, spacing: 12) {
            Text("Pod health").font(.headline)
            if pods.isEmpty {
                Text(model.failures[.pods] ?? "No pods in this scope.")
                    .foregroundStyle(ClaudeTheme.textSecondary).frame(maxWidth: .infinity, minHeight: 120)
            } else {
                Chart(states, id: \.0) { state, count in
                    if count > 0 {
                        SectorMark(angle: .value(state.title, count), innerRadius: .ratio(0.76), angularInset: 1)
                            .foregroundStyle(state.color).cornerRadius(3)
                    }
                }
                .frame(minHeight: 138, idealHeight: 170)
                .overlay {
                    VStack(spacing: 2) {
                        Text(pods.count, format: .number).font(.title2.weight(.semibold))
                        Text("Pods").font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                    }
                }
                Grid(horizontalSpacing: 16, verticalSpacing: 7) {
                    ForEach(0..<2, id: \.self) { row in
                        GridRow {
                            ForEach(0..<2, id: \.self) { col in
                                let entry = states[row * 2 + col]
                                HStack(spacing: 5) {
                                    Circle().fill(entry.0.color).frame(width: 7, height: 7)
                                    Text(entry.0.title)
                                    Spacer(minLength: 2)
                                    Text(entry.1, format: .number).monospacedDigit()
                                }
                            }
                        }
                    }
                }.font(.caption)
            }
        }
    }

    private func resourceSection(_ title: String, items: [KubeResource], kind: KubeKind?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(title).font(.headline)
                Text(items.count, format: .number).foregroundStyle(ClaudeTheme.textSecondary)
                Spacer()
                if let kind {
                    Button("View All") { model.page = .resources(kind) }
                        .buttonStyle(.link)
                }
            }
            if let kind, let error = model.failures[kind] {
                Text(error).foregroundStyle(ClaudeTheme.textSecondary)
            } else if items.isEmpty {
                Text(model.loading ? "Loading…" : "No \(title.lowercased()) in this scope.")
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }
            ForEach(items.prefix(6)) { item in
                Divider()
                KubernetesResourceRow(item: item)
            }
        }
        .overviewPanel()
    }
}

private extension View {
    func overviewPanel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(16).claudeCard()
    }
}

extension KubeHealth {
    var title: String {
        switch self {
        case .healthy: "Healthy"
        case .warning: "Warning"
        case .failed: "Failed"
        case .neutral: "Other"
        }
    }
}
