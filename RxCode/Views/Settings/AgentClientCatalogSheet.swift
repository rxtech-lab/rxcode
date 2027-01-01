import RxCodeChatKit
import AgentManagementUI
import RxAgentClients
import RxAgentCore
import RxCodeCore
import SwiftUI

/// "Install Client…" sheet: Claude Code, Codex, Google Antigravity and the ACP
/// registry. Installs open the version sheet and download in the Downloads window.
struct AgentClientCatalogSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var search: String
    @State private var sheet: AgentSettingsSheet?
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    init(search: String = "") { _search = State(initialValue: search) }

    private var manager: AgentClientManager { appState.agentClientManager }

    private struct BuiltIn: Identifiable {
        let target: AgentClientInstallTarget
        let clientID: AgentClientID
        let glyph: AgentClientIconTile.Glyph
        let detail: String
        let installed: Bool
        var id: String { target.id }
    }

    private var builtIns: [BuiltIn] {
        [
            BuiltIn(target: .client(.claudeCode, name: "Claude Code"), clientID: .claudeCode,
                    glyph: .asset("ClaudeProvider"), detail: String(localized: "Anthropic’s command-line coding agent"),
                    installed: manager.nativeInstallation(for: .claude) != nil),
            BuiltIn(target: .client(.codex, name: "Codex"), clientID: .codex,
                    glyph: .asset("CodexProvider"), detail: String(localized: "OpenAI’s command-line coding agent"),
                    installed: manager.nativeInstallation(for: .codex) != nil),
            BuiltIn(target: .antigravity, clientID: .antigravity,
                    glyph: .remote(appState.antigravityIconURL), detail: String(localized: "Official Google Antigravity CLI (agy)"),
                    installed: manager.antigravity != nil),
        ].filter { matches($0.target.displayName, $0.detail) }
    }

    private var registry: [ACPRegistryEntry] {
        manager.catalog
            .filter { $0.isCompatible && $0.id != "antigravity-acp" }
            .filter { matches($0.name, $0.id, $0.description) }
    }

    private var installedRegistryIDs: Set<String> {
        Set(manager.profiles.compactMap { $0.installation.registryID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            searchBar
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            content
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) {
            if let statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
                    Text(verbatim: statusMessage)
                }
                .agentStatusCapsule()
                .task(id: statusMessage) {
                    try? await Task.sleep(for: .seconds(4))
                    if !Task.isCancelled { self.statusMessage = nil }
                }
            }
        }
        .agentSettingsSheets(sheet: $sheet, onMessage: { statusMessage = $0 }, onError: { errorMessage = $0 })
        .alert("Agent Error", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task {
            if manager.catalog.isEmpty { await appState.refreshAgentClientsFromView() }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Install Client")
                    .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                Text("Choose Claude Code, Codex, Google Antigravity, or an ACP registry client.")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Add Custom Client…") { sheet = .edit(nil) }
                .disabled(manager.lastStorageError != nil)
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(20)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: ClaudeTheme.size(11)))
                TextField("Search agents", text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: ClaudeTheme.size(12)))
                if !search.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") { search = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ClaudeTheme.border, lineWidth: 1))

            Button {
                Task { await manager.refresh(force: true) }
            } label: {
                if manager.isRefreshing {
                    ProgressView().controlSize(.small).frame(width: 16, height: 16)
                } else {
                    Image(systemName: "arrow.clockwise").frame(width: 16, height: 16)
                }
            }
            .disabled(manager.isRefreshing)
            .help("Refresh registry")
        }
    }

    @ViewBuilder
    private var content: some View {
        let builtIns = builtIns
        let registry = registry
        if builtIns.isEmpty && registry.isEmpty && !search.isEmpty {
            ContentUnavailableView.search(text: search)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !builtIns.isEmpty {
                        section("Command-line agents") {
                            ForEach(builtIns) { builtInRow($0) }
                        }
                    }
                    section("ACP registry") {
                        if registry.isEmpty {
                            registryPlaceholder
                        } else {
                            ForEach(registry) { registryRow($0) }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
    }

    @ViewBuilder
    private var registryPlaceholder: some View {
        if manager.isRefreshing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading registry…")
            }
            .font(.system(size: ClaudeTheme.size(11)))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else {
            ContentUnavailableView {
                Label("Registry Unavailable", systemImage: "network")
            } description: {
                Text(manager.lastRegistryError ?? String(localized: "Check your network connection and refresh the registry."))
            } actions: {
                Button("Retry") { Task { await manager.refresh(force: true) } }
            }
            .frame(maxWidth: .infinity, minHeight: 200)
        }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func builtInRow(_ item: BuiltIn) -> some View {
        AgentSettingsCard {
            AgentClientIconTile(glyph: item.glyph)
        } content: {
            Text(verbatim: item.target.displayName)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
            Text(verbatim: item.detail)
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
        } trailing: {
            if item.installed {
                installedBadge
                if !manager.readiness(for: item.clientID).isSignedIn {
                    Button("Sign In…") { sheet = .signIn(item.clientID, account: nil) }
                        .controlSize(.small)
                }
            } else {
                Button("Install…") {
                    sheet = .install(item.target, installedVersion: nil, initialVersion: nil)
                }
                .controlSize(.small)
            }
        }
    }

    private func registryRow(_ entry: ACPRegistryEntry) -> some View {
        AgentSettingsCard {
            AgentClientIconTile(glyph: .remote(entry.icon))
        } content: {
            HStack(spacing: 6) {
                Text(verbatim: entry.name)
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                AgentClientTag(text: "v\(entry.version)", monospaced: true)
            }
            if !entry.description.isEmpty {
                Text(verbatim: entry.description)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text(verbatim: distributionSummary(entry.distribution))
                .font(.system(size: ClaudeTheme.size(10), design: .monospaced))
                .foregroundStyle(ClaudeTheme.textTertiary)
                .lineLimit(1)
        } trailing: {
            if installedRegistryIDs.contains(entry.id) {
                installedBadge
            } else {
                Button("Add…") {
                    sheet = .install(.registry(entry, replacingProfileID: nil), installedVersion: nil, initialVersion: nil)
                }
                .controlSize(.small)
                .disabled(manager.lastStorageError != nil)
            }
        }
    }

    private var installedBadge: some View {
        Label("Installed", systemImage: "checkmark.circle.fill")
            .font(.system(size: ClaudeTheme.size(11), weight: .medium))
            .foregroundStyle(ClaudeTheme.statusSuccess)
    }

    private func matches(_ fields: String...) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private func distributionSummary(_ distribution: ACPRegistryEntry.Distribution) -> String {
        var parts: [String] = []
        if let npx = distribution.npx { parts.append("npx \(npx.package)") }
        if let uvx = distribution.uvx { parts.append("uvx \(uvx.package)") }
        if let binary = distribution.binary, !binary.isEmpty {
            parts.append("binary (\(binary.keys.sorted().joined(separator: ", ")))")
        }
        return parts.joined(separator: " · ")
    }
}
