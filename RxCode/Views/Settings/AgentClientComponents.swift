import AgentManagementUI
import RxAgentClients
import RxAgentCore
import RxCodeCore
import SwiftUI

// MARK: - Card Chrome

/// Shared row chrome for every agent in Settings → Agent, so the RxCode Agent,
/// Claude Code, Codex, Google Antigravity and ACP clients read as one list.
struct AgentSettingsCard<Icon: View, Content: View, Trailing: View>: View {
    @ViewBuilder var icon: Icon
    @ViewBuilder var content: Content
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            icon
            VStack(alignment: .leading, spacing: 4) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) { trailing }
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
        )
    }
}

/// Rounded icon tile used by agent rows and install sheets.
struct AgentClientIconTile: View {
    enum Glyph {
        case asset(String)
        case remote(String?)
        case symbol(String, Color)
    }

    let glyph: Glyph
    var size: CGFloat = 32

    var body: some View {
        Group {
            switch glyph {
            case .asset(let name):
                Image(name).resizable().interpolation(.high).scaledToFit()
                    .padding(size * 0.19)
            case .remote(let url):
                ACPIconView(url: url, size: size * 0.56)
            case .symbol(let name, let color):
                Image(systemName: name)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
        .frame(width: size, height: size)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: size * 0.26))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.26)
                .strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 1)
        )
        .accessibilityHidden(true)
    }

    static func glyph(for clientID: AgentClientID, iconURL: String? = nil) -> Glyph {
        switch clientID {
        case .claudeCode: .asset("ClaudeProvider")
        case .codex: .asset("CodexProvider")
        default: .remote(iconURL)
        }
    }
}

/// Small capsule tag such as a version number or launch kind.
struct AgentClientTag: View {
    let text: String
    var monospaced = false

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: ClaudeTheme.size(10), weight: .medium, design: monospaced ? .monospaced : .default))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(ClaudeTheme.surfaceSecondary, in: Capsule())
    }
}

/// Status dot plus label, e.g. "Signed in".
struct AgentClientStatusLabel: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(verbatim: text)
        }
        .font(.system(size: ClaudeTheme.size(11)))
        .foregroundStyle(.secondary)
    }
}

// MARK: - Update Button

/// Prominent pill that offers an available update.
struct AgentUpdateButton: View {
    let version: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                Text("Update")
                    .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                Text(verbatim: version)
                    .font(.system(size: ClaudeTheme.size(10), weight: .medium).monospacedDigit())
                    .opacity(0.85)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(
                    LinearGradient(
                        colors: [ClaudeTheme.statusSuccess, ClaudeTheme.statusSuccess.mix(with: .black, by: 0.18)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
            )
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: ClaudeTheme.statusSuccess.opacity(hovering ? 0.45 : 0.25), radius: hovering ? 6 : 3, y: 1)
            .brightness(hovering ? 0.05 : 0)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help("Update to \(version)")
        .accessibilityLabel("Update to \(version)")
    }
}

// MARK: - Accounts

/// Circular monogram for an agent account.
struct AgentAccountAvatar: View {
    let name: String
    var size: CGFloat = 18

    private var initial: String {
        name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
    }

    private var tint: Color {
        let palette: [Color] = [.blue, .indigo, .purple, .pink, .orange, .teal, .green, .cyan]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[hash % palette.count]
    }

    var body: some View {
        Text(verbatim: initial)
            .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                Circle().fill(LinearGradient(colors: [tint.opacity(0.95), tint.mix(with: .black, by: 0.25)],
                                             startPoint: .top, endPoint: .bottom))
            )
            .accessibilityHidden(true)
    }
}

/// Native menu content for switching between a client's accounts.
struct AgentAccountMenuContent: View {
    @Environment(AppState.self) private var appState
    let clientID: AgentClientID
    let clientName: String
    let onReconnect: (ClientAccount) -> Void
    let onAdd: () -> Void
    let onManage: () -> Void
    let onError: (String) -> Void

    private var manager: AgentClientManager { appState.agentClientManager }

    var body: some View {
        let accounts = manager.accounts(for: clientID)
        Picker("\(clientName) Accounts", selection: Binding<UUID?>(
            get: { manager.activeAccount(for: clientID)?.id },
            set: { select($0) }
        )) {
            Text("Default").tag(UUID?.none)
            ForEach(accounts) { account in
                Text(verbatim: account.name).tag(Optional(account.id))
            }
        }
        .pickerStyle(.inline)
        Divider()
        Button("Add Account…", systemImage: "plus", action: onAdd)
        Button("Manage Accounts…", systemImage: "person.2", action: onManage)
    }

    private func select(_ id: UUID?) {
        do {
            if let account = try appState.switchAgentAccount(id, for: clientID) {
                onReconnect(account)
            }
        } catch {
            onError(error.localizedDescription)
        }
    }
}

extension AppState {
    /// Switches the active account for one client. Returns the account when its saved
    /// session has expired and the user needs to sign in again.
    @discardableResult
    func switchAgentAccount(_ id: UUID?, for clientID: AgentClientID) throws -> ClientAccount? {
        guard agentClientManager.activeAccount(for: clientID)?.id != id else { return nil }
        try agentClientManager.selectAccount(id, for: clientID)
        Task { await handleAgentClientManagerRevisionChange() }
        guard agentClientManager.activeAccountExpired(for: clientID) else { return nil }
        return agentClientManager.activeAccount(for: clientID)
    }
}

/// Compact account chip used in Settings rows.
struct AgentAccountChip: View {
    @Environment(AppState.self) private var appState
    let clientID: AgentClientID
    let clientName: String
    let onReconnect: (ClientAccount) -> Void
    let onAdd: () -> Void
    let onManage: () -> Void
    let onError: (String) -> Void

    var body: some View {
        let name = appState.agentClientManager.activeAccount(for: clientID)?.name ?? String(localized: "Default")
        Menu {
            AgentAccountMenuContent(
                clientID: clientID, clientName: clientName,
                onReconnect: onReconnect, onAdd: onAdd, onManage: onManage, onError: onError
            )
        } label: {
            HStack(spacing: 6) {
                AgentAccountAvatar(name: name, size: 16)
                Text(verbatim: name)
                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: 110, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: ClaudeTheme.size(8), weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background(ClaudeTheme.surfaceSecondary, in: Capsule())
            .overlay(Capsule().strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 1))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch \(clientName) account")
        .accessibilityLabel("\(clientName) account")
        .accessibilityValue(name)
    }
}

// MARK: - Install / Update Sheet

/// Picks a version, then hands the download to the Downloads window, like the
/// runtime installer on main.
struct AgentClientVersionSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let target: AgentClientInstallTarget
    var installedVersion: String?
    var initialVersion: String?
    var completion: (@MainActor (Result<String, Error>) -> Void)?

    @State private var versions: [String] = []
    @State private var selection = "latest"
    @State private var loading = false
    @State private var versionError: String?

    private var manager: AgentClientManager { appState.agentClientManager }
    private var updating: Bool { installedVersion != nil }

    private var supportsLatestAlias: Bool {
        if case .client(let id, _) = target { return id == .claudeCode || id == .codex }
        return false
    }

    private var defaultVersion: String {
        if let initialVersion { return initialVersion }
        switch target {
        case .client(let id, _): return supportsLatestAlias ? "latest" : (manager.latestVersion(for: id) ?? "latest")
        case .antigravity: return "latest"
        case .registry(let entry, _): return entry.version
        }
    }

    private var choices: [String] {
        var result: [String] = supportsLatestAlias ? ["latest"] : []
        for version in [initialVersion, defaultVersion].compactMap({ $0 }) + versions where !result.contains(version) {
            result.append(version)
        }
        return result
    }

    private var icon: AgentClientIconTile.Glyph {
        switch target {
        case .client(let id, _):
            let profile = manager.profiles.first { AgentClientID.acp($0.installation.registryID ?? $0.id) == id }
            return AgentClientIconTile.glyph(for: id, iconURL: profile?.installation.icon)
        case .antigravity: return .remote(appState.antigravityIconURL)
        case .registry(let entry, _): return .remote(entry.icon)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                AgentClientIconTile(glyph: icon, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(updating ? "Update \(target.displayName)" : "Install \(target.displayName)")
                        .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                    Text(installedVersion.map { "Currently installed: \($0)" } ?? String(localized: "Not installed"))
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                if target == .antigravity {
                    LabeledContent("Version", value: String(localized: "Latest release"))
                } else {
                    HStack(spacing: 8) {
                        Picker("Version", selection: $selection) {
                            ForEach(choices, id: \.self) { version in
                                Text(version == "latest" ? String(localized: "Latest stable release") : version)
                                    .tag(version)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(choices.count <= 1 && loading)
                        if loading { ProgressView().controlSize(.small) }
                    }
                    if let versionError {
                        HStack(spacing: 6) {
                            Text(versionError).foregroundStyle(.secondary)
                            Button("Retry") { Task { await loadVersions() } }.buttonStyle(.link)
                        }
                        .font(.system(size: ClaudeTheme.size(11)))
                    }
                }
                Label("Download progress appears in the Downloads window.", systemImage: "arrow.down.circle")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
                if case .registry = target {
                    Label("Install only clients you trust. ACP clients can run commands on your Mac.", systemImage: "info.circle")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)

            Spacer(minLength: 0)
            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(updating ? "Update" : "Install") {
                    appState.startAgentClientInstall(target, version: selection, completion: completion)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 460)
        .frame(minHeight: 280, idealHeight: 280, maxHeight: .infinity, alignment: .topLeading)
        .task {
            selection = defaultVersion
            await loadVersions()
        }
    }

    private func loadVersions() async {
        guard target != .antigravity else { return }
        loading = true
        versionError = nil
        defer { loading = false }
        do {
            switch target {
            case .client(let id, _): versions = try await manager.availableVersions(for: id)
            case .registry(let entry, _): versions = try await manager.registry.versions(for: entry)
            case .antigravity: break
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            versionError = String(localized: "Couldn’t load published versions.")
        }
    }
}
