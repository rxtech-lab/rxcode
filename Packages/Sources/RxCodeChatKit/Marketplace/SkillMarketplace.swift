import RxCodeCore
import SwiftUI

/// The catalog belongs to the caller. Installed state and mutations always use the same destination.
public struct SkillMarketplace: View {
    private let isEmbedded: Bool
    private let plugins: [MarketplacePlugin]
    private let loading: Bool
    private let isInstalled: (MarketplacePlugin) -> Bool
    private let status: (MarketplacePlugin) -> PluginInstallStatus
    private let refresh: @MainActor () async -> Void
    private let install: @MainActor (MarketplacePlugin) async throws -> Void
    private let remove: @MainActor (MarketplacePlugin) async throws -> Void
    private let destination: String?
    private let target: AnyView?
    private let sourceCount: Int
    private let initialPluginID: String?
    @State private var openedSuggestion = false
    private let sourceError: String?
    private let manageSources: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var selectedFilter = "All"
    @State private var selectedPlugin: MarketplacePlugin?

    public init(
        isEmbedded: Bool, plugins: [MarketplacePlugin], loading: Bool,
        isInstalled: @escaping (MarketplacePlugin) -> Bool,
        status: @escaping (MarketplacePlugin) -> PluginInstallStatus,
        refresh: @escaping @MainActor () async -> Void,
        install: @escaping @MainActor (MarketplacePlugin) async throws -> Void,
        remove: @escaping @MainActor (MarketplacePlugin) async throws -> Void,
        destination: String? = nil, target: AnyView? = nil, sourceCount: Int = 0,
        sourceError: String? = nil, manageSources: (() -> Void)? = nil, initialPluginID: String? = nil
    ) {
        self.initialPluginID = initialPluginID
        self.isEmbedded = isEmbedded
        self.plugins = plugins
        self.loading = loading
        self.isInstalled = isInstalled
        self.status = status
        self.refresh = refresh
        self.install = install
        self.remove = remove
        self.destination = destination
        self.target = target
        self.sourceCount = sourceCount
        self.sourceError = sourceError
        self.manageSources = manageSources
    }

    public var body: some View {
        marketplaceContent
            #if os(macOS)
            .frame(width: isEmbedded ? nil : 860, height: isEmbedded ? nil : 720)
            #endif
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sensoryFeedback(.selection, trigger: selectedFilter)
            .sensoryFeedback(.selection, trigger: selectedPlugin?.id) { $1 != nil }
            .sensoryFeedback(.impact(weight: .light), trigger: loading) { $1 && !plugins.isEmpty }
            .onChange(of: loading, initial: true) { _, loading in
                guard !loading, !openedSuggestion, let initialPluginID else { return }
                openedSuggestion = true
                selectedPlugin = plugins.first { $0.id == initialPluginID }
                if selectedPlugin == nil { searchText = String(initialPluginID.split(separator: "/").last ?? "") }
            }
            .sheet(item: $selectedPlugin) { plugin in
                PluginDetailView(
                    plugin: plugin, isInstalled: isInstalled(plugin), installStatus: status(plugin),
                    destination: destination, install: install, remove: remove
                )
                .focusable(false)
            }
    }

    private var marketplaceContent: some View {
        VStack(spacing: 0) {
            headerBar
            ClaudeThemeDivider()
            searchAndFilterBar
            if let manageSources, sourceCount > 0 || sourceError != nil {
                ClaudeThemeDivider()
                customSourcesBar(manageSources)
            }
            ClaudeThemeDivider()
            pluginGrid
                .overlay {
                    if loading && !plugins.isEmpty {
                        ProgressView("Refreshing catalog…")
                            .padding(20)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            #if os(macOS)
            Image(systemName: "brain.head.profile")
                .font(.system(size: ClaudeTheme.size(16)))
                .foregroundStyle(ClaudeTheme.accent)
            #endif

            VStack(alignment: .leading, spacing: 2) {
                ViewThatFits(in: .horizontal) {
                    Text("Skill Marketplace").fixedSize()
                    Text("Skills")
                }
                .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                #if os(iOS)
                if let destination {
                    Text(verbatim: destination).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                #endif
            }

            Spacer(minLength: 0)
            target?.lineLimit(1)

            if let manageSources {
                Button(action: manageSources) {
                    Label("Add Git Source", systemImage: "plus")
                        .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Add a skill catalog from a GitHub repository")
            }

            Button {
                Task { await refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: ClaudeTheme.size(13)))
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.borderless)
            .disabled(loading)
            .accessibilityLabel("Refresh")
            .help("Refresh")

            if !isEmbedded {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close")
                .help("Close")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Search & Filter

    private var searchAndFilterBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: ClaudeTheme.size(12)))
                    .foregroundStyle(.secondary)

                TextField("Search skills…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: ClaudeTheme.size(13)))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                if !searchText.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") { searchText = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ClaudeTheme.inputBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(ClaudeTheme.border.opacity(0.5), lineWidth: 1)
            )

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip("All")
                    filterChip("Installed")

                    ForEach(availableMarketplaces, id: \.self) { label in
                        filterChip(label)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private func customSourcesBar(_ manage: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .foregroundStyle(.secondary)
            if sourceCount == 0 {
                Text("No custom Git sources").foregroundStyle(.secondary)
            } else {
                Text("\(sourceCount) custom Git source\(sourceCount == 1 ? "" : "s")")
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
            }
            if let sourceError {
                Text(verbatim: sourceError)
                    .foregroundStyle(ClaudeTheme.statusError)
                    .lineLimit(1)
            }
            Spacer()
            Button("Manage", action: manage).buttonStyle(.borderless)
        }
        .font(.system(size: ClaudeTheme.size(12)))
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(ClaudeTheme.surfacePrimary.opacity(0.45))
    }

    private func filterChip(_ label: String) -> some View {
        Button {
            selectedFilter = label
        } label: {
            Text(LocalizedStringKey(label))
                .font(.system(size: ClaudeTheme.size(11), weight: selectedFilter == label ? .semibold : .regular))
                .foregroundStyle(selectedFilter == label ? ClaudeTheme.textOnAccent : ClaudeTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(selectedFilter == label ? ClaudeTheme.accent : ClaudeTheme.surfaceSecondary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Plugin Grid

    private var pluginGrid: some View {
        Group {
            if loading && plugins.isEmpty {
                ProgressView("Loading catalog…")
            } else if plugins.isEmpty {
                ContentUnavailableView {
                    Label("No skills available", systemImage: "puzzlepiece.extension")
                } actions: {
                    Button("Try Again") { Task { await refresh() } }
                }
            } else if filteredPlugins.isEmpty {
                ContentUnavailableView("No results found", systemImage: "magnifyingglass")
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(filteredPlugins) { plugin in
                            Button {
                                selectedPlugin = plugin
                            } label: {
                                PluginCard(
                                    plugin: plugin, isInstalled: isInstalled(plugin),
                                    installStatus: status(plugin)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var columns: [GridItem] {
        #if os(iOS)
        [GridItem(.adaptive(minimum: 280))]
        #else
        [GridItem(.flexible()), GridItem(.flexible())]
        #endif
    }

    private var filteredPlugins: [MarketplacePlugin] {
        plugins.filter { plugin in
            let matchesFilter = selectedFilter == "All"
                || (selectedFilter == "Installed" ? isInstalled(plugin) : plugin.marketplaceLabel == selectedFilter)
            return matchesFilter && plugin.matchesSearch(searchText)
        }
    }

    private var availableMarketplaces: [String] {
        var counts: [String: Int] = [:]
        for plugin in plugins {
            counts[plugin.marketplaceLabel, default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }.map(\.key)
    }
}

// MARK: - Plugin Card (for grid)

private struct PluginCard: View {
    let plugin: MarketplacePlugin
    let isInstalled: Bool
    let installStatus: PluginInstallStatus

    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Tags
            HStack(spacing: 4) {
                Text(plugin.categoryLabel)
                    .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                    .foregroundStyle(ClaudeTheme.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ClaudeTheme.accent.opacity(0.08))
                    .clipShape(Capsule())

                if plugin.marketplaceLabel != plugin.categoryLabel {
                    Text(plugin.marketplaceLabel)
                        .font(.system(size: ClaudeTheme.size(10)))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ClaudeTheme.surfacePrimary)
                        .clipShape(Capsule())
                }

                Spacer()
            }

            // Name
            Text(plugin.catalogName)
                .font(.system(size: ClaudeTheme.size(14), weight: .semibold))

            // Description
            Text(plugin.description)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(.secondary)
                .lineLimit(3)

            // Bottom info
            HStack(spacing: 6) {
                Image(systemName: "person")
                    .font(.system(size: ClaudeTheme.size(10)))
                    .foregroundStyle(.secondary)
                Text(plugin.author)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)

                Spacer()

                installBadge
            }
        }
        .padding(14)
        .background(ClaudeTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(ClaudeTheme.border.opacity(isHovering ? 0.8 : 0.5), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

    @ViewBuilder
    private var installBadge: some View {
        switch installStatus {
        case .notInstalled:
            if isInstalled {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                    Text("Installed")
                        .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                        .foregroundStyle(ClaudeTheme.statusSuccess)
                }
            }
        case .installing:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Installing…")
                    .font(.system(size: ClaudeTheme.size(10)))
                    .foregroundStyle(.secondary)
            }
        case .installed:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: ClaudeTheme.size(10)))
                    .foregroundStyle(ClaudeTheme.statusSuccess)
                Text("Installed")
                    .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                    .foregroundStyle(ClaudeTheme.statusSuccess)
            }
        case .failed(let message):
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: ClaudeTheme.size(10)))
                    .foregroundStyle(ClaudeTheme.statusError)
                Text("Failed")
                    .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                    .foregroundStyle(ClaudeTheme.statusError)
            }
            .help(message)
        }
    }
}

// MARK: - Plugin Detail View

private struct PluginDetailView: View {
    let plugin: MarketplacePlugin
    let isInstalled: Bool
    let installStatus: PluginInstallStatus
    let destination: String?
    let install: @MainActor (MarketplacePlugin) async throws -> Void
    let remove: @MainActor (MarketplacePlugin) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRemoval = false
    @State private var activity: LocalizedStringKey?
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Button {
                    dismiss()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                        Text("Back")
                            .font(.system(size: ClaudeTheme.size(13)))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .focusable(false)

                Spacer()

                actionButton
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            ClaudeThemeDivider()

            // Content
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Category
                    HStack(spacing: 6) {
                        Text(plugin.categoryLabel)
                            .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                            .foregroundStyle(ClaudeTheme.accentText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(ClaudeTheme.accent.opacity(0.08))
                            .clipShape(Capsule())

                        Text(plugin.sourceType.rawValue)
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(ClaudeTheme.surfacePrimary)
                            .clipShape(Capsule())
                    }

                    // Name
                    Text(plugin.catalogName)
                        .font(.system(size: ClaudeTheme.size(22), weight: .bold))

                    // Description
                    MarkdownContentView(text: plugin.description, style: .rxCodeCompact)
                        .textSelection(.enabled)

                    ClaudeThemeDivider()

                    // Info grid
                    Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                        infoRow(label: "Author", value: plugin.author)
                        infoRow(label: "Market", value: plugin.marketplace)
                        infoRow(label: "Category", value: plugin.categoryLabel)
                        if plugin.skillNames.count > 1 {
                            infoRow(label: "Skills", value: plugin.skillNames.joined(separator: ", "))
                        }
                        if !plugin.homepage.isEmpty {
                            infoRow(label: "Homepage", value: plugin.homepage)
                        }
                    }

                    ClaudeThemeDivider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Agent Availability")
                            .font(.system(size: ClaudeTheme.size(12), weight: .semibold))

                        Group {
                            if let destination {
                                Text("This skill adds standing instructions to every turn with \(destination).")
                            } else {
                                Text("Installed skills are managed by Flowcy, sourced from OpenAI Agent Skills and compatible catalogs, and enabled for Claude Code, Codex, and ACP agents where supported.")
                            }
                        }
                        .font(.system(size: ClaudeTheme.size(12)))
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ClaudeTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(24)
            }
        }
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 620, minHeight: 450, idealHeight: 500)
        #endif
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(activity != nil)
        .interactiveDismissDisabled(activity != nil)
        .runtimeFeedback(activity: activity, notice: $notice, successes: successes)
        .sensoryFeedback(.error, trigger: errorMessage) { $1 != nil }
        .confirmationDialog(
            "Remove \(plugin.catalogName)?", isPresented: $confirmingRemoval, titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) { perform(removing: true) }
        } message: {
            if let destination { Text("This removes the skill from \(destination).") }
        }
        .alert("Skill Marketplace", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func infoRow(label: String, value: String) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch installStatus {
        case .installing:
            ProgressView().controlSize(.small)
        case .failed:
            Button("Retry") { perform(removing: false) }.buttonStyle(.borderedProminent)
        case .notInstalled where !isInstalled:
            Button("Install") { perform(removing: false) }.buttonStyle(.borderedProminent)
        default:
            Button("Remove", role: .destructive) { confirmingRemoval = true }
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                .foregroundStyle(ClaudeTheme.statusError)
        }
    }

    private func perform(removing: Bool) {
        guard activity == nil else { return }
        notice = nil
        activity = removing ? "Removing \(plugin.name)…" : "Installing \(plugin.name)…"
        Task {
            defer { activity = nil }
            do {
                if removing {
                    try await remove(plugin)
                    notice = "\(plugin.name) removed"
                } else {
                    try await install(plugin)
                    notice = "\(plugin.name) installed"
                }
                successes += 1
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
