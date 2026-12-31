import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// A chart's README and Chart.yaml details, with a version picker and an
/// Install button that continues to the install view in the same sheet.
struct HelmChartDetailSheet: View {
    @Environment(KubernetesModel.self) private var model
    let helm: Helm
    let chart: Helm.Chart
    let close: () -> Void

    @State private var versions: [Helm.Chart] = []
    @State private var version: String
    @State private var metadata: ChartMetadata?
    @State private var readme: String?
    @State private var loading = true
    @State private var error: String?
    @State private var installing = false

    init(helm: Helm, chart: Helm.Chart, close: @escaping () -> Void) {
        self.helm = helm
        self.chart = chart
        self.close = close
        _version = State(initialValue: chart.version)
    }

    private var selectedChart: Helm.Chart {
        chart.with(version: version, appVersion: versions.first { $0.version == version }?.appVersion)
    }

    var body: some View {
        HelmSheetSize.apply(NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    overview
                    Divider()
                    readmeSection
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClaudeTheme.background)
            .appThemeForeground()
            .navigationTitle("Chart: \(chart.name)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { close() }
                }
                if !model.isRemote {
                    ToolbarItem(placement: .confirmationAction) {
                        installButton
                    }
                }
            }
            .navigationDestination(isPresented: $installing) {
                if let context = model.context {
                    HelmInstallView(helm: helm, chart: chart, context: context, namespace: model.namespace ?? "default",
                                    version: version, close: close)
                }
            }
        })
        .task { versions = (try? await helm.versions(of: chart)) ?? [] }
        .task(id: version) { await load() }
    }

    private var installButton: some View {
        Button("Install") { installing = true }
            .buttonStyle(.borderedProminent)
            .disabled(model.context == nil || !chart.isInstallable)
            .help(model.context == nil ? "Choose a cluster first" : "Install \(chart.name) \(version)")
    }

    // MARK: - Overview

    private var overview: some View {
        HStack(alignment: .top, spacing: 22) {
            icon
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 16) {
                    Text(metadata?.description ?? chart.description ?? chart.shortName)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    installButton.controlSize(.large)
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 12) {
                    GridRow {
                        label("Version")
                        Picker("Version", selection: $version) {
                            if !versions.contains(where: { $0.version == version }) { Text(version).tag(version) }
                            ForEach(versions, id: \.version) { Text($0.version).tag($0.version) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 320, alignment: .leading)
                    }
                    if let appVersion = selectedChart.appVersion ?? metadata?.appVersion {
                        row("App version") { Text(appVersion).textSelection(.enabled) }
                    }
                    if let home = metadata?.home, let url = URL(string: home) {
                        row("Home") { Link(home, destination: url) }
                    }
                    if let maintainers = metadata?.maintainers, !maintainers.isEmpty {
                        row("Maintainers") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(maintainers, id: \.self) { maintainer in
                                    if let link = maintainer.url.flatMap(URL.init(string:)) {
                                        Link(maintainer.name, destination: link)
                                    } else {
                                        Text(maintainer.email.map { "\(maintainer.name) <\($0)>" } ?? maintainer.name)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                    if let keywords = metadata?.keywords, !keywords.isEmpty {
                        row("Keywords") {
                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(keywords, id: \.self) { keyword in
                                    Text(keyword)
                                        .font(.callout)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 5))
                                }
                            }
                        }
                    }
                    if let sources = metadata?.sources, !sources.isEmpty {
                        row("Sources") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(sources, id: \.self) { source in
                                    if let url = URL(string: source), url.scheme == "https" {
                                        Link(source, destination: url).lineLimit(1).truncationMode(.middle)
                                    } else {
                                        Text(source).lineLimit(1).truncationMode(.middle)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var icon: some View {
        let url = metadata?.icon.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
        RoundedRectangle(cornerRadius: 10)
            .fill(.white)
            .frame(width: 120, height: 120)
            .overlay {
                if let url {
                    AsyncImage(url: url) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFit()
                        } else {
                            placeholderIcon
                        }
                    }
                    .padding(12)
                } else {
                    placeholderIcon
                }
            }
    }

    private var placeholderIcon: some View {
        Image(systemName: "shippingbox.fill")
            .font(.system(size: 44))
            .foregroundStyle(.gray)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(ClaudeTheme.textSecondary)
            .gridColumnAlignment(.leading)
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            label(title)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - README

    @ViewBuilder private var readmeSection: some View {
        if let readme, !readme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            MarkdownContentView(text: readme)
                .textSelection(.enabled)
        } else if loading {
            ProgressView("Loading README…").frame(maxWidth: .infinity).padding(.vertical, 40)
        } else if let error {
            ContentUnavailableView {
                Label("Details Unavailable", systemImage: "exclamationmark.triangle")
            } description: { Text(error) } actions: {
                Button("Retry") { Task { await load() } }
            }
            .frame(maxWidth: .infinity)
        } else {
            ContentUnavailableView("No README", systemImage: "doc.text",
                                   description: Text("This chart version doesn't include a README."))
                .frame(maxWidth: .infinity)
        }
    }

    private func load() async {
        let target = chart.with(version: version, appVersion: nil)
        loading = true
        error = nil
        defer { if target.version == version { loading = false } }
        let helm = helm
        async let info = try? helm.metadata(of: target)
        async let text: Result<String, Error> = Self.readme(helm: helm, chart: target)
        let (meta, result) = await (info, text)
        guard !Task.isCancelled, target.version == version else { return }
        metadata = meta ?? metadata
        switch result {
        case .success(let value): readme = value
        case .failure(let failure):
            readme = nil
            error = failure.localizedDescription
        }
    }

    private static func readme(helm: Helm, chart: Helm.Chart) async -> Result<String, Error> {
        do { return .success(try await helm.show(.readme, chart: chart)) } catch { return .failure(error) }
    }
}
