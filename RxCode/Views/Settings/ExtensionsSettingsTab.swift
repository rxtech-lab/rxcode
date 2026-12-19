import ExtensionFoundation
import ImageIO
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeExtensionBuild
import SwiftUI

struct ExtensionsSettingsTab: View {
    @Environment(AppState.self) private var appState
    @State private var installing: ExtensionCatalogItem?
    @State private var selected: InstalledExtensionMetadata?
    @State private var removal: ExtensionRemoval?
    @State private var showingApprovals = false
    @State private var revealID: String?
    @State private var showingAPI = false
    @State private var marketplace = false
    @State private var refreshing = false
    @State private var query = ""
    @State private var catalogError: String?
    @State private var monitor: AppExtensionPoint.Monitor?
    @State private var failure: String?
    @State private var revision = 0
    @State private var installed: [InstalledExtensionMetadata]?
    @State private var enabledIDs = Set<String>()
    private let catalog = ExtensionCatalogController.shared
    private let supportsCatalog = ExtensionPluginAPI.v2Enabled
    private let suppliedIdentities: [String: String]?

    init(enabledIdentities: [String: String]? = nil, marketplace: Bool = false) {
        _marketplace = State(initialValue: marketplace)
        suppliedIdentities = enabledIdentities
    }

    var body: some View {
        let key = discoveryKey
        VStack(spacing: 16) {
            header
            controls
            if let failure {
                warning("macOS extension access is unavailable.").help(failure)
            }
            if let catalogError, marketplace || catalog.installed.isEmpty { warning(catalogError) }
            if marketplace {
                availableSection
            } else {
                installedSection
                if showingApprovals {
                    SystemExtensionBrowser()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("extension.approvals.browser")
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .extensionRemoval($removal) { revision += 1 }
        .sheet(item: $installing) { item in
            ExtensionInstallSheet(item: item, updating: catalog.installed[item.id] != nil) {
                query = ""
                marketplace = false
                revealID = catalog.installed[item.id]?.bundleIdentifier
                showingApprovals = catalog.needsSystemEnablement.contains(item.id)
                revision += 1
            }
        }
        .sheet(item: $selected) { item in
            ExtensionDetailSheet(item: item, sceneState: appState, onUninstall: { revision += 1 })
        }
        .sheet(isPresented: $showingAPI) {
            NavigationStack {
                ScrollView { PluginAPICard().padding() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("Extension API")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showingAPI = false } }
                    }
            }
            .frame(minWidth: 560, minHeight: 460)
        }
        .task {
            guard suppliedIdentities == nil else { return }
            do {
                monitor = try await AgentExtensionRuntime.shared.discoveryMonitor()
            } catch { failure = error.localizedDescription }
        }
        .task(id: key) { await discover(key) }
        .task(id: appState.rxUser?.id) {
            installing = nil
            if supportsCatalog, suppliedIdentities == nil { await refreshCatalog() }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Extensions").font(.title2.bold())
                .contextMenu {
                    // macOS can omit unapproved external extensions from the list.
                    if !marketplace && !showingApprovals {
                        Button("macOS Approvals", systemImage: "lock.shield") { showingApprovals = true }
                    }
                }
            Spacer()
            Button("Extension API", systemImage: "info.circle") { showingAPI = true }
                .labelStyle(.iconOnly).help("Extension API")
            Button("Refresh", systemImage: "arrow.clockwise") {
                revision += 1
                if supportsCatalog { Task { await refreshCatalog() } }
            }
            .labelStyle(.iconOnly).help("Refresh").disabled(refreshing)
            .overlay { if refreshing { ProgressView().controlSize(.small).background(ClaudeTheme.background) } }
            if !marketplace && showingApprovals {
                Button("Done") { showingApprovals = false }
                    .accessibilityIdentifier("extension.approvals.done")
                    .help("Close macOS extension access")
            }
        }
        .buttonStyle(.borderless)
    }

    private var controls: some View {
        HStack(spacing: 14) {
            if supportsCatalog {
                Picker("Extensions", selection: $marketplace) {
                    Text("Installed").tag(false)
                    Text("Marketplace").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .onChange(of: marketplace) { _, showingMarketplace in
                    query = ""
                    if showingMarketplace, suppliedIdentities == nil, !refreshing {
                        Task { await refreshCatalog() }
                    }
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search extensions", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ClaudeTheme.borderSubtle))
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct DiscoveryKey: Equatable {
        let identities: [String: String]
        let generations: [String]
        let verified: [String: ExtensionVerificationDetails]
        let revision: Int
    }

    private var discoveryKey: DiscoveryKey {
        let names = (monitor?.identities ?? []).map { ($0.bundleIdentifier, $0.localizedName) }
        return DiscoveryKey(
            identities: suppliedIdentities ?? Dictionary(names, uniquingKeysWith: { first, _ in first }),
            generations: AgentExtensionRuntime.shared.panels.map(\.generation),
            verified: supportsCatalog ? catalog.installed.compactMapValues(\.verification) : [:],
            revision: revision
        )
    }

    private func discover(_ key: DiscoveryKey) async {
        let verified = supportsCatalog ? Array(catalog.installed.values) : []
        let result = await Task.detached(priority: .userInitiated) {
            let managed = Set(verified.map(\.bundleIdentifier))
            let local = InstalledExtensionMetadata.inventory(enabled: key.identities, managed: managed)
            return (verified + local).sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }.value
        guard !Task.isCancelled else { return }
        installed = result
        enabledIDs = Set(key.identities.keys)
    }

    private func refreshCatalog() async {
        refreshing = true
        defer { refreshing = false }
        do {
            try await catalog.refresh()
            catalogError = nil
        } catch { catalogError = error.localizedDescription }
    }

    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder private var availableSection: some View {
        let term = search
        let releases = catalog.available.filter {
            term.isEmpty || $0.name.localizedStandardContains(term) || $0.id.localizedStandardContains(term)
        }
        if releases.isEmpty {
            if refreshing { loading }
            else if !search.isEmpty { noResults }
            else {
                ContentUnavailableView("No compatible releases available", systemImage: "puzzlepiece.extension")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(releases) { release in
                        let installed = catalog.installed[release.id]
                        let current = installed?.manifest.map {
                            ExtensionCatalogService.compareVersions($0.version, release.version) != .orderedAscending
                        } ?? false
                        MarketplaceReleaseRow(iconURL: release.iconURL, name: release.name, version: release.version,
                            publisher: release.publisherText,
                            compatibility: release.compatibilityText, access: release.accessText,
                            action: current ? "Installed" : installed == nil ? "Install…" : "Update…") {
                            if current { selected = installed }
                            else { installing = release }
                        }
                        .disabled(catalog.pendingRemovals.contains(release.id))
                    }
                }
            }
        }
    }

    @ViewBuilder private var installedSection: some View {
        let term = search
        let all = installed ?? []
        let items = term.isEmpty ? all : all.filter {
            $0.name.localizedStandardContains(term) || $0.id.localizedStandardContains(term)
        }
        if items.isEmpty && catalog.pendingRemovals.isEmpty {
            if installed == nil { loading }
            else if !search.isEmpty { noResults }
            else {
                ContentUnavailableView {
                    Label("No Extensions Installed", systemImage: "puzzlepiece.extension")
                } description: {
                    Text("Install an extension from Marketplace or create one in a project chat.")
                } actions: {
                    if supportsCatalog { Button("Browse Marketplace") { marketplace = true } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(catalog.pendingRemovals.sorted(), id: \.self) { id in
                            HStack {
                                warning("Uninstall incomplete · \(catalog.installed[id]?.name ?? id)")
                                Button("Retry Uninstall…") { removal = ExtensionRemoval(retrying: id) }
                            }
                        }
                        ForEach(items) { item in
                            ExtensionRow(item: item, enabled: monitor == nil && suppliedIdentities == nil ? nil : enabledIDs.contains(item.id),
                                         review: showingApprovals ? nil : { showingApprovals = true },
                                         select: { selected = item }, uninstall: { removal = ExtensionRemoval(item) })
                        }
                    }
                }
                .onChange(of: items.map(\.id), initial: true) { _, ids in
                    guard let revealID, ids.contains(revealID) else { return }
                    proxy.scrollTo(revealID, anchor: .top)
                    self.revealID = nil
                }
            }
        }
    }

    private var loading: some View { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
    private var noResults: some View {
        ContentUnavailableView.search(text: search).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Plugin API

private struct PluginAPICard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: ClaudeTheme.size(16)))
                    .foregroundStyle(ClaudeTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Supported Plugin API")
                        .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                APIVersionBadge(version: ExtensionPluginAPI.version, compatible: true)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(ExtensionPluginAPI.capabilities) { capability in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: capability.symbol)
                            .font(.system(size: ClaudeTheme.size(12)))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: capability.title)
                                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                            Text(verbatim: capability.detail)
                                .font(.system(size: ClaudeTheme.size(10.5)))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ClaudeTheme.surfaceTertiary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding(14)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ClaudeTheme.borderSubtle))
    }

    private var subtitle: String {
        #if DEBUG
        if ExtensionPluginAPI.v2Enabled { return String(localized: "Extension API 2.0 preview is enabled.") }
        return "Debug build tracks the unreleased API on main. Release builds support \(ExtensionPluginAPI.releaseVersion)."
        #else
        "Extensions built for a different plugin API show a compatibility warning."
        #endif
    }
}

struct APIVersionBadge: View {
    let version: String?
    let compatible: Bool

    var body: some View {
        HStack(spacing: 4) {
            if !compatible {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            Text(verbatim: version.map { "API \($0)" } ?? "API unknown")
        }
        .font(.system(size: ClaudeTheme.size(10.5), weight: .semibold, design: .monospaced))
        .foregroundStyle(compatible ? ClaudeTheme.accentText : ClaudeTheme.statusWarning)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background((compatible ? ClaudeTheme.accentSubtle : ClaudeTheme.statusWarning.opacity(0.14)), in: Capsule())
    }
}

// MARK: - Rows

private struct ExtensionRow: View {
    let item: InstalledExtensionMetadata
    let enabled: Bool?
    let review: (() -> Void)?
    let select: () -> Void
    let uninstall: () -> Void
    @Environment(AppState.self) private var appState
    @State private var disabling = false
    @State private var confirmDisable = false
    @State private var enabling = false
    @State private var error: String?
    private let catalog = ExtensionCatalogController.shared

    private var locallyDisabled: Bool {
        if item.isDevelopment { return AgentExtensionRuntime.shared.pausedDevelopment.contains(item.id) }
        return item.manifest.map { catalog.disabledIDs.contains($0.id) } ?? false
    }

    private func changeEnabled(_ enabled: Bool) {
        disabling = true
        Task {
            defer { disabling = false }
            do {
                if item.isDevelopment {
                    try await AgentExtensionRuntime.shared.setDevelopmentEnabled(enabled, identifier: item.id, state: appState)
                } else if let id = item.manifest?.id {
                    try await catalog.setEnabled(enabled, id: id)
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private var needsApproval: Bool {
        guard item.verification?.blocked != true, !locallyDisabled else { return false }
        return enabled == false || (item.verification != nil && item.manifest.map { catalog.needsSystemEnablement.contains($0.id) } == true)
    }

    private var status: (String, Color) {
        if item.verification?.blocked == true { return ("Blocked", ClaudeTheme.statusWarning) }
        if locallyDisabled { return ("Disabled", .secondary) }
        if needsApproval { return ("Needs macOS approval", ClaudeTheme.statusWarning) }
        if item.verification != nil, let id = item.manifest?.id {
            if let text = catalog.toolStatus(id) {
                return (text, catalog.ready(id) ? .green : ClaudeTheme.statusWarning)
            }
        }
        return enabled == true ? ("Enabled", .green) : ("Installed", .secondary)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: select) {
                HStack(spacing: 12) {
                    MarketplaceIcon(name: item.name, url: catalog.release(for: item)?.iconURL, size: 40, fallback: item.icon)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(verbatim: item.name).font(.headline).lineLimit(1)
                            if item.verification != nil {
                                Image(systemName: "checkmark.seal.fill").foregroundStyle(.tint).help("Verified by RxCode")
                            }
                            if !item.compatibility.isCompatible {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ClaudeTheme.statusWarning)
                                    .help(ExtensionPluginAPI.warning(for: item.compatibility) ?? "")
                            }
                        }
                        Text(verbatim: [item.isDevelopment ? "Development" : item.verification?.source.capitalized ?? "External",
                                        item.version].compactMap { $0 }.joined(separator: " · "))
                            .font(.callout).foregroundStyle(ClaudeTheme.textSecondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !needsApproval || review == nil {
                        let state = status
                        HStack(spacing: 6) {
                            Circle().fill(state.1).frame(width: 7, height: 7)
                            Text(verbatim: state.0).font(.callout).foregroundStyle(ClaudeTheme.textSecondary).lineLimit(2)
                        }
                        .frame(maxWidth: 165, alignment: .trailing)
                    }
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("extension.detail." + item.id)
            .help(item.bundleIdentifier)
            if needsApproval, let review {
                Button("Review Access", systemImage: "lock.shield", action: review)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("extension.review." + item.id)
                    .help("Approve this extension in macOS")
            }
            if item.isDevelopment || (item.verification?.blocked == false && item.manifest.map({ !catalog.pendingRemovals.contains($0.id) }) == true) {
                Toggle("Enable in RxCode", isOn: Binding(
                    get: { !locallyDisabled },
                    set: { enabled in
                        if !enabled { confirmDisable = true }
                        else if item.isDevelopment { changeEnabled(true) }
                        else { enabling = true }
                    }
                ))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .help("Enable or disable in RxCode")
                .accessibilityIdentifier("extension.toggle." + item.id)
                .disabled(disabling)
                .overlay { if disabling { ProgressView().controlSize(.small) } }
                .sheet(isPresented: $enabling) { ExtensionInstallSheet(enabling: item) }
                .confirmationDialog("Disable this extension in RxCode?", isPresented: $confirmDisable) {
                    Button("Disable") { changeEnabled(false) }
                    Button("Cancel", role: .cancel) {}
                }
                .alert("Couldn’t update extension", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(error ?? "") }
            }
            if item.canUninstall {
                Divider().frame(height: 22)
                Button("Uninstall \(item.name)…", systemImage: "trash", role: .destructive, action: uninstall)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Uninstall \(item.name)…")
                    .accessibilityIdentifier("extension.uninstall." + item.id)
            }
        }
        .padding(14)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(ClaudeTheme.borderSubtle))
    }
}

struct ExtensionIconView: View {
    let icon: InstalledExtensionMetadata.Icon
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(LinearGradient(colors: [ClaudeTheme.accent.opacity(0.85), ClaudeTheme.accent.opacity(0.55)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.system(size: size * 0.48))
                            .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: icon) {
            image = nil
            guard icon != .none else { return }
            let source = icon
            let thumbnail = await Task.detached(priority: .utility) {
                Self.thumbnail(source)
            }.value
            guard !Task.isCancelled, let thumbnail else { return }
            image = NSImage(cgImage: thumbnail, size: NSSize(width: size, height: size))
        }
    }

    nonisolated private static func thumbnail(_ icon: InstalledExtensionMetadata.Icon) -> CGImage? {
        switch icon {
        case .image(let url):
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 128,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        case .application(let url):
            var rect = CGRect(x: 0, y: 0, width: 128, height: 128)
            return NSWorkspace.shared.icon(forFile: url.path).cgImage(forProposedRect: &rect, context: nil, hints: nil)
        case .none: return nil
        }
    }
}
