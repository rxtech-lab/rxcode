import RxCodeCore
import SwiftUI

enum HelmPage: String, CaseIterable, Identifiable {
    case charts, releases, repositories, plugins

    var id: Self { self }
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .charts: "shippingbox"
        case .releases: "shippingbox.and.arrow.backward"
        case .repositories: "books.vertical"
        case .plugins: "puzzlepiece.extension"
        }
    }
    var supportsNamespace: Bool { self == .releases }
}

struct KubernetesHelmBrowser: View {
    @Environment(KubernetesModel.self) private var model
    let page: HelmPage
    var customHelm: Helm?
    @State private var charts: [Helm.Chart] = []
    @State private var releases: [Helm.Release] = []
    @State private var repositories: [Helm.Repository] = []
    @State private var plugins: [Helm.Plugin] = []
    @State private var search = ""
    @State private var lastRequest: KubernetesModel.Query?
    @State private var error: String?
    @State private var adding = false
    @State private var addingPlugin = false
    @State private var chartSheet: ChartSheet?
    @State private var selectedChart: Helm.Chart.ID?
    @State private var updating = false

    private var helm: Helm { customHelm ?? model.helm }

    private enum ChartSheet: Identifiable {
        case details(Helm.Chart)
        case install(Helm.Chart, context: String, namespace: String)

        var id: String {
            switch self {
            case .details(let chart): "details/\(chart.id)"
            case .install(let chart, _, _): "install/\(chart.id)"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Search \(page.title.lowercased())", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 290)
                Spacer()
                if page == .releases {
                    Button("Browse Charts", systemImage: "shippingbox") { model.page = .helm(.charts) }
                } else if !model.isRemote {
                    if page == .plugins {
                        Button("Install Plugin…", systemImage: "plus") { addingPlugin = true }
                    } else {
                        Button("Update Indexes", systemImage: "arrow.triangle.2.circlepath") { updateIndexes() }
                            .help("Download updated chart indexes for all Helm repositories")
                        Button("Add Repository…", systemImage: "plus") { adding = true }
                    }
                }
            }
            .padding(14)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ClaudeTheme.background)
        .appThemeForeground()
        .disabled(updating)
        .overlay {
            if updating {
                ProgressView("Updating repository indexes…").padding().glassEffect()
            }
        }
        .task(id: model.query) { await load() }
        .onChange(of: page) { search = "" }
        .sheet(isPresented: $adding) { HelmAddRepositorySheet(helm: helm) }
        .sheet(isPresented: $addingPlugin) { HelmPluginSheet(helm: helm) }
        .sheet(item: $chartSheet) { sheet in
            switch sheet {
            case .details(let chart):
                HelmChartDetailSheet(helm: helm, chart: chart) { chartSheet = nil }
            case .install(let chart, let context, let namespace):
                HelmInstallSheet(helm: helm, chart: chart, context: context, namespace: namespace) { chartSheet = nil }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if lastRequest?.target != model.target || lastRequest?.page != .helm(page) || lastRequest?.context != model.context || lastRequest?.namespace != model.namespace {
            ProgressView("Loading Helm \(page.title)…")
        } else if let error {
            ContentUnavailableView {
                Label("Helm \(page.title) Unavailable", systemImage: "exclamationmark.triangle")
            } description: { Text(error) } actions: {
                Button("Retry") { Task { await model.refresh() } }
            }
        } else {
            switch page {
            case .charts: chartTable
            case .releases: releaseTable
            case .repositories: repositoryTable
            case .plugins: pluginTable
            }
        }
    }

    @ViewBuilder private var pluginTable: some View {
        let items = plugins.filter { matches($0.name) || matches($0.type ?? "") }
        if items.isEmpty {
            empty("Install a trusted plugin to extend the Helm CLI on this Mac.")
        } else {
            Table(items) {
                TableColumn("Plugin", value: \.name)
                TableColumn("Version") { Text($0.version.isEmpty ? "—" : $0.version) }
                TableColumn("Type") { Text($0.type ?? "—") }
                TableColumn("Provenance") { Text($0.provenance ?? "—") }
            }.scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private var chartTable: some View {
        let items = charts.filter { matches($0.name) || matches($0.description ?? "") }
        if items.isEmpty {
            empty("Add a Helm repository or update its index to find charts.")
        } else {
            Table(items, selection: $selectedChart) {
                TableColumn("Chart") { chart in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(chart.name).fontWeight(.medium).lineLimit(1)
                        if let description = chart.description, !description.isEmpty {
                            Text(description).font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                                .lineLimit(1).help(description)
                        }
                    }.padding(.vertical, 4)
                }
                TableColumn("Version", value: \.version).width(min: 80, ideal: 110, max: 160)
                TableColumn("") { chart in
                    if model.isRemote {
                        Button("Details") { chartSheet = .details(chart) }
                            .buttonStyle(.bordered)
                            .disabled(!chart.isInstallable)
                    } else {
                        Button("Install…") { install(chart) }
                            .buttonStyle(.bordered)
                            .disabled(model.context == nil || !chart.isInstallable)
                            .help(model.context == nil ? "Choose a cluster first" : "Install \(chart.name)")
                    }
                }.width(90)
            }
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: Helm.Chart.ID.self) { ids in
                if let chart = ids.first.flatMap({ id in items.first { $0.id == id } }) {
                    Button("Show Details", systemImage: "doc.text") { chartSheet = .details(chart) }
                    if !model.isRemote {
                        Button("Install…", systemImage: "square.and.arrow.down") { install(chart) }
                            .disabled(model.context == nil || !chart.isInstallable)
                    }
                }
            } primaryAction: { ids in
                // Double-click opens the chart's README and details.
                if let chart = ids.first.flatMap({ id in items.first { $0.id == id } }), chart.isInstallable {
                    chartSheet = .details(chart)
                }
            }
        }
    }

    @ViewBuilder private var releaseTable: some View {
        let items = releases.filter { matches($0.id) || matches($0.chart) || matches($0.status) }
        if items.isEmpty {
            empty("Install a chart or choose another namespace.")
        } else {
            Table(items) {
                TableColumn("Name", value: \.name)
                TableColumn("Namespace", value: \.namespace)
                TableColumn("Chart", value: \.chart)
                TableColumn("Status") { item in
                    HStack(spacing: 6) {
                        Circle().fill(statusColor(item.status)).frame(width: 7, height: 7)
                        Text(item.status)
                    }
                }
            }.scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private var repositoryTable: some View {
        let items = repositories.filter { matches($0.name) || matches($0.displayURL) }
        if items.isEmpty {
            empty("Add a repository to browse and install Helm charts.")
        } else {
            Table(items) {
                TableColumn("Repository", value: \.name).width(min: 120, ideal: 175, max: 250)
                TableColumn("URL") { repo in
                    Text(repo.displayURL).textSelection(.enabled).help(repo.displayURL)
                }
            }.scrollContentBackground(.hidden)
        }
    }

    private func install(_ chart: Helm.Chart) {
        guard let context = model.context else { return }
        chartSheet = .install(chart, context: context, namespace: model.namespace ?? "default")
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "deployed": ClaudeTheme.statusSuccess
        case "failed": ClaudeTheme.statusError
        default: ClaudeTheme.statusWarning
        }
    }

    private func matches(_ text: String) -> Bool {
        search.isEmpty || text.localizedCaseInsensitiveContains(search)
    }

    @ViewBuilder private func empty(_ description: String) -> some View {
        if search.isEmpty {
            ContentUnavailableView("No Helm \(page.title)", systemImage: page.icon, description: Text(description))
        } else {
            ContentUnavailableView.search(text: search)
        }
    }

    private func load() async {
        let query = model.query
        guard query.page == .helm(page) else { return }
        defer { if !Task.isCancelled { lastRequest = query } }
        do {
            switch page {
            case .charts:
                let result = try await helm.charts()
                try Task.checkCancellation()
                charts = result
            case .repositories:
                let result = try await helm.repositories()
                try Task.checkCancellation()
                repositories = result
            case .plugins:
                let result = try await helm.plugins()
                try Task.checkCancellation()
                plugins = result
            case .releases:
                guard let context = query.context else {
                    error = model.configError ?? "Choose a cluster to view installed releases."
                    return
                }
                let result = try await helm.releases(context: context, namespace: query.namespace)
                try Task.checkCancellation()
                releases = result
            }
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func updateIndexes() {
        updating = true
        Task {
            defer { updating = false }
            do {
                try await helm.updateRepositories()
                await model.refresh()
                model.notice = "Helm repository indexes updated"
            } catch {
                model.actionError = error.localizedDescription
            }
        }
    }
}
