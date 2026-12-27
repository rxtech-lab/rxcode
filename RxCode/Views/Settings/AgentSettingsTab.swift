import RxCodeChatKit
import AgentManagementUI
import RxAgentClients
import RxAgentCore
import RxCodeCore
import SwiftUI
import TipKit

struct ACPVersionSelection: Identifiable {
    let agent: ACPRegistryAgent
    let client: ACPClientSpec?
    var initialVersion: String?

    var id: String {
        client?.id ?? agent.id
    }
}

/// Sheets presented from Settings → Agent and its catalog.
enum AgentSettingsSheet: Identifiable {
    case install(AgentClientInstallTarget, installedVersion: String?, initialVersion: String?)
    case signIn(AgentClientID, account: ClientAccount?)
    case signOut(AgentClientID)
    case addAccount(AgentClientID)
    case accounts(AgentClientID)
    case edit(ACPClientProfile?)
    case catalog

    var id: String {
        switch self {
        case .install(let target, _, _): "install-\(target.id)"
        case .signIn(let id, let account): "sign-in-\(id.rawValue)-\(account?.id.uuidString ?? "")"
        case .signOut(let id): "sign-out-\(id.rawValue)"
        case .addAccount(let id): "add-account-\(id.rawValue)"
        case .accounts(let id): "accounts-\(id.rawValue)"
        case .edit(let profile): "edit-\(profile?.id ?? "new")"
        case .catalog: "catalog"
        }
    }
}

/// Settings → Agent: one list with the RxCode Agent, Claude Code, Codex,
/// Google Antigravity and installed ACP clients. New clients are added from
/// the Install Client sheet; downloads run in the Downloads window.
struct AgentSettingsTab: View {
    @Environment(AppState.self) private var appState

    @State private var sheet: AgentSettingsSheet?
    @State private var pendingRemoval: AgentSettingsRemoval?
    @State private var busyMessage: String?
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    private var manager: AgentClientManager { appState.agentClientManager }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if !appState.incompleteMigratedClients.isEmpty {
                    incompleteMigrationBanner
                }
                if let issue = manager.lastStorageError {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.statusWarning)
                }
                installedSection
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay(alignment: .bottom) { statusOverlay }
        .agentSettingsSheets(sheet: $sheet, onMessage: { statusMessage = $0 }, onError: { errorMessage = $0 })
        .alert(
            Text("Remove \(pendingRemoval?.name ?? "")?"),
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { removal in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { remove(removal) }
        } message: { removal in
            Text(verbatim: removal.message)
        }
        .alert("Agent Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .onChange(of: manager.revision) { _, _ in
            Task { await appState.handleAgentClientManagerRevisionChange() }
        }
        .task {
            await appState.refreshAgentClientsFromView()
            await appState.handleAgentClientManagerRevisionChange()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agent")
                    .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                Text("Manage your installed agent runtimes and accounts.")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                checkForUpdates()
            } label: {
                if manager.isRefreshing {
                    ProgressView().controlSize(.small).frame(width: 16, height: 16)
                } else {
                    Image(systemName: "arrow.clockwise").frame(width: 16, height: 16)
                }
            }
            .disabled(manager.isRefreshing)
            .help("Refresh agents and check for updates")
            .accessibilityLabel("Check for Updates")
            Button("Install Client…") { sheet = .catalog }
                .buttonStyle(.borderedProminent)
                .popoverTip(RxCodeTips.ACPTip(), arrowEdge: .top)
        }
    }

    // MARK: - Installed

    private var installedSection: some View {
        VStack(spacing: 8) {
            LocalAgentSettingsRow()
            ForEach([AgentRuntimeInstaller.Runtime.claude, .codex]) { runtime in
                if manager.nativeInstallation(for: runtime) != nil {
                    nativeRow(runtime)
                }
            }
            if manager.antigravity != nil {
                antigravityRow
            }
            ForEach(manager.profiles) { profile in
                acpRow(profile)
            }
            if !manager.hasLoaded && manager.isRefreshing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking installed agents…")
                }
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else if missingBuiltInClients {
                Button {
                    sheet = .catalog
                } label: {
                    Label("Add Claude Code, Codex, Antigravity or an ACP client…", systemImage: "plus.circle")
                        .font(.system(size: ClaudeTheme.size(11)))
                }
                .buttonStyle(.link)
                .padding(.top, 4)
            }
        }
    }

    private var missingBuiltInClients: Bool {
        manager.nativeInstallation(for: .claude) == nil
            || manager.nativeInstallation(for: .codex) == nil
            || manager.antigravity == nil
    }

    // MARK: - Native Rows

    private func nativeRow(_ runtime: AgentRuntimeInstaller.Runtime) -> some View {
        let clientID: AgentClientID = runtime == .claude ? .claudeCode : .codex
        let installation = manager.nativeInstallation(for: runtime)
        let readiness = manager.readiness(for: clientID)
        let target = AgentClientInstallTarget.client(clientID, name: runtime.displayName)
        return AgentSettingsCard {
            AgentClientIconTile(glyph: AgentClientIconTile.glyph(for: clientID))
        } content: {
            titleLine(runtime.displayName, version: installation?.version, tags: installation?.isManaged == true ? ["Managed"] : [])
            HStack(spacing: 6) {
                status(for: readiness, clientID: clientID)
                if let identity = readiness.activeAccountIdentity {
                    Text(verbatim: "· \(identity)")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            if let path = installation?.executablePath {
                pathText(path)
            }
        } trailing: {
            accountChip(clientID, name: runtime.displayName)
            if let update = readiness.updateVersion {
                AgentUpdateButton(version: update) {
                    sheet = .install(target, installedVersion: installation?.version, initialVersion: update)
                }
            } else if readiness.state == .authRequired || readiness.state == .authExpired {
                signInButton(clientID)
            }
            Menu("Manage…") {
                updateItems(target, clientID: clientID, installedVersion: installation?.version, update: readiness.updateVersion)
                Divider()
                accountItems(clientID, signedIn: readiness.isSignedIn, supportsAccounts: true, canSignOut: readiness.isSignedIn)
                if installation?.isManaged == true {
                    Divider()
                    Button("Remove…", role: .destructive) {
                        pendingRemoval = AgentSettingsRemoval(
                            kind: .client(clientID), name: runtime.displayName,
                            message: String(localized: "RxCode’s managed copy will be removed. Separately installed copies are managed outside RxCode.")
                        )
                    }
                }
            }
            .fixedSize()
            .controlSize(.small)
        }
    }

    // MARK: - Antigravity Row

    private var antigravityRow: some View {
        let clientID = AgentClientID.antigravity
        let installation = manager.antigravity
        let readiness = manager.readiness(for: clientID)
        return AgentSettingsCard {
            AgentClientIconTile(glyph: .remote(appState.antigravityIconURL))
        } content: {
            titleLine("Google Antigravity", version: installation?.version, tags: ["agy"])
            HStack(spacing: 6) {
                if manager.isAntigravityEnvironmentOnly {
                    AgentClientStatusLabel(text: String(localized: "Environment credentials"), color: ClaudeTheme.statusWarning)
                } else {
                    status(for: readiness, clientID: clientID)
                }
                if let identity = readiness.activeAccountIdentity {
                    Text(verbatim: "· \(identity)")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            if let path = installation?.executablePath {
                pathText(path)
            }
        } trailing: {
            if appState.antigravityUpdateInProgress || appState.antigravityUninstallInProgress {
                ProgressView().controlSize(.small)
            }
            if let update = readiness.updateVersion {
                AgentUpdateButton(version: update) {
                    sheet = .install(.antigravity, installedVersion: installation?.version, initialVersion: update)
                }
            } else if !readiness.isSignedIn && !manager.isAntigravityEnvironmentOnly {
                signInButton(clientID)
            }
            Menu("Manage…") {
                updateItems(.antigravity, clientID: clientID, installedVersion: installation?.version,
                            update: readiness.updateVersion, allowsVersionChoice: false)
                Divider()
                accountItems(clientID, signedIn: readiness.isSignedIn, supportsAccounts: false, canSignOut: readiness.isSignedIn)
                if let path = appState.uninstallableAntigravityCLIPath {
                    Divider()
                    Button("Uninstall CLI…", role: .destructive) {
                        pendingRemoval = AgentSettingsRemoval(
                            kind: .antigravity(path: path), name: "Antigravity CLI",
                            message: String(localized: "This removes the `agy` executable at \(path). Your Google sign-in and chat history are kept.")
                        )
                    }
                }
            }
            .fixedSize()
            .controlSize(.small)
            .disabled(appState.antigravityUpdateInProgress || appState.antigravityUninstallInProgress)
        }
    }

    // MARK: - ACP Rows

    private func acpRow(_ profile: ACPClientProfile) -> some View {
        let item = profile.installation
        let clientID = AgentClientID.acp(item.registryID ?? profile.id)
        let readiness = manager.readiness(for: clientID)
        let entry = item.registryID.flatMap { id in manager.catalog.first { $0.id == id } }
        let spec = appState.acpClients.first { $0.id == profile.id }
        return AgentSettingsCard {
            AgentClientIconTile(glyph: .remote(item.icon ?? spec?.iconURL ?? entry?.icon))
                .opacity(profile.enabled ? 1 : 0.5)
        } content: {
            titleLine(item.name, version: item.version, tags: [launchKind(item.launch)])
            HStack(spacing: 6) {
                if profile.hasCredentials && profile.enabled {
                    AgentClientStatusLabel(text: String(localized: "Credentials saved"), color: ClaudeTheme.statusSuccess)
                } else {
                    status(for: readiness, clientID: clientID)
                }
                Text(verbatim: "· \(modelSummary(spec))")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } trailing: {
            if profile.enabled {
                accountChip(clientID, name: item.name)
            }
            if let update = readiness.updateVersion, let entry {
                AgentUpdateButton(version: update) {
                    sheet = .install(.registry(entry, replacingProfileID: profile.id),
                                     installedVersion: item.version, initialVersion: update)
                }
            }
            Menu("Manage…") {
                Toggle("Enabled", isOn: Binding(
                    get: { profile.enabled },
                    set: { setEnabled($0, profile: profile) }
                ))
                if let entry {
                    let target = AgentClientInstallTarget.registry(entry, replacingProfileID: profile.id)
                    Divider()
                    updateItems(target, clientID: clientID, installedVersion: item.version, update: readiness.updateVersion)
                }
                Divider()
                accountItems(clientID, signedIn: profile.hasAccount, supportsAccounts: true,
                             canSignOut: profile.hasCredentials || profile.supportsLogout)
                Button("Edit…") { sheet = .edit(profile) }
                Divider()
                Button("Remove…", role: .destructive) {
                    pendingRemoval = AgentSettingsRemoval(
                        kind: .client(clientID), name: item.name,
                        message: String(localized: "“\(item.name)” will be removed from RxCode.")
                    )
                }
            }
            .fixedSize()
            .controlSize(.small)
        }
    }

    // MARK: - Row Pieces

    private func titleLine(_ name: String, version: String?, tags: [String]) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: name)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                .lineLimit(1)
            if let version, !version.isEmpty {
                AgentClientTag(text: version.hasPrefix("v") ? version : "v\(version)", monospaced: true)
            }
            ForEach(tags, id: \.self) { AgentClientTag(text: $0) }
        }
    }

    private func pathText(_ path: String) -> some View {
        Text(verbatim: path)
            .font(.system(size: ClaudeTheme.size(10), design: .monospaced))
            .foregroundStyle(ClaudeTheme.textTertiary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }

    @ViewBuilder
    private func status(for readiness: AgentClientReadiness, clientID: AgentClientID) -> some View {
        let isACP = clientID != .claudeCode && clientID != .codex && clientID != .antigravity
        switch readiness.state {
        case .ready:
            AgentClientStatusLabel(text: isACP && !readiness.isSignedIn ? String(localized: "Ready") : String(localized: "Signed in"),
                                   color: ClaudeTheme.statusSuccess)
        case .authRequired:
            AgentClientStatusLabel(text: String(localized: "Signed out"), color: ClaudeTheme.statusWarning)
        case .authExpired:
            AgentClientStatusLabel(text: String(localized: "Session expired"), color: ClaudeTheme.statusWarning)
        case .authenticating:
            AgentClientStatusLabel(text: String(localized: "Signing in…"), color: ClaudeTheme.statusRunning)
        case .incompleteConfiguration:
            AgentClientStatusLabel(text: String(localized: "Needs configuration"), color: ClaudeTheme.statusWarning)
        case .disabled:
            AgentClientStatusLabel(text: String(localized: "Disabled"), color: .gray)
        case .notInstalled:
            AgentClientStatusLabel(text: String(localized: "Not installed"), color: ClaudeTheme.statusError)
        }
    }

    private func signInButton(_ clientID: AgentClientID) -> some View {
        Button("Sign In…") { sheet = .signIn(clientID, account: nil) }
            .controlSize(.small)
    }

    private func accountChip(_ clientID: AgentClientID, name: String) -> some View {
        AgentAccountChip(
            clientID: clientID, clientName: name,
            onReconnect: { sheet = .signIn(clientID, account: $0) },
            onAdd: { sheet = .addAccount(clientID) },
            onManage: { sheet = .accounts(clientID) },
            onError: { errorMessage = $0 }
        )
    }

    @ViewBuilder
    private func updateItems(
        _ target: AgentClientInstallTarget,
        clientID: AgentClientID,
        installedVersion: String?,
        update: String?,
        allowsVersionChoice: Bool = true
    ) -> some View {
        if let update {
            Button("Update to \(update)…") {
                sheet = .install(target, installedVersion: installedVersion, initialVersion: update)
            }
        }
        if allowsVersionChoice {
            Button("Install Version…") {
                sheet = .install(target, installedVersion: installedVersion, initialVersion: nil)
            }
        }
        Button("Check for Updates") { checkForUpdates(clientID: clientID) }
    }

    @ViewBuilder
    private func accountItems(_ clientID: AgentClientID, signedIn: Bool, supportsAccounts: Bool, canSignOut: Bool) -> some View {
        Button(signedIn ? "Sign In Again…" : "Sign In…") { sheet = .signIn(clientID, account: nil) }
        if canSignOut {
            Button("Sign Out…") { sheet = .signOut(clientID) }
        }
        if supportsAccounts {
            Button("Add Account…") { sheet = .addAccount(clientID) }
            Button("Manage Accounts…") { sheet = .accounts(clientID) }
        }
    }

    // MARK: - Status Overlay

    @ViewBuilder
    private var statusOverlay: some View {
        if let text = busyMessage ?? (appState.antigravityUninstallInProgress ? String(localized: "Uninstalling Antigravity CLI…") : nil) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verbatim: text)
            }
            .agentStatusCapsule()
        } else if let statusMessage {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
                Text(verbatim: statusMessage)
                Button("Dismiss", systemImage: "xmark.circle.fill") { self.statusMessage = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            .agentStatusCapsule()
            .task(id: statusMessage) {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { self.statusMessage = nil }
            }
        }
    }

    // MARK: - Migration Banner

    private var incompleteMigrationBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(
                "Some migrated ACP clients need attention",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
            .foregroundStyle(ClaudeTheme.statusWarning)

            ForEach(appState.incompleteMigratedClients) { notice in
                let detail = migrationNoticeSummary(notice)
                Text("• \(notice.displayName): \(detail)")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(ClaudeTheme.statusWarning.opacity(0.45), lineWidth: 1)
        )
    }

    private func migrationNoticeSummary(_ notice: LegacyAgentConfigImporter.IncompleteClientNotice) -> String {
        var parts: [String] = []
        if notice.requiresExecutableReentry {
            parts.append("re-enter executable command and enable")
        }
        if !notice.omittedEnvKeys.isEmpty {
            parts.append("sign in or re-enter \(notice.omittedEnvKeys.joined(separator: ", "))")
        }
        if notice.omittedArgCount > 0 {
            parts.append("\(notice.omittedArgCount) sensitive argument(s) omitted")
        }
        return parts.joined(separator: "; ")
    }

    // MARK: - Actions

    private func checkForUpdates(clientID: AgentClientID? = nil) {
        statusMessage = nil
        Task {
            if let clientID {
                busyMessage = String(localized: "Checking for updates…")
                defer { busyMessage = nil }
                do {
                    try await manager.checkForUpdates(clientID: clientID, force: true)
                    let readiness = manager.readiness(for: clientID)
                    statusMessage = readiness.updateVersion.map { String(localized: "Version \($0) is available.") }
                        ?? String(localized: "Already up to date.")
                } catch {
                    errorMessage = error.localizedDescription
                }
            } else {
                await manager.refresh(force: true)
                await appState.refreshAgentInstallations()
                await appState.handleAgentClientManagerRevisionChange()
                let ids: [AgentClientID] = [.claudeCode, .codex, .antigravity]
                    + manager.profiles.map { .acp($0.installation.registryID ?? $0.id) }
                let updates = ids.filter { manager.updateAvailable(for: $0) != nil }.count
                statusMessage = updates == 0
                    ? String(localized: "All agents are up to date.")
                    : String(localized: "\(updates) update(s) available.")
            }
        }
    }

    private func setEnabled(_ enabled: Bool, profile: ACPClientProfile) {
        var updated = profile
        updated.enabled = enabled
        do {
            try manager.saveProfile(updated)
            statusMessage = enabled ? String(localized: "Client enabled.") : String(localized: "Client disabled.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func remove(_ removal: AgentSettingsRemoval) {
        busyMessage = String(localized: "Removing \(removal.name)…")
        Task {
            defer { busyMessage = nil }
            do {
                switch removal.kind {
                case .client(let clientID):
                    try await manager.remove(clientID: clientID)
                case .antigravity(let path):
                    try await appState.uninstallAntigravityOfficialCLI(at: path)
                    await manager.refresh(checkUpdates: false)
                }
                await appState.handleAgentClientManagerRevisionChange()
                statusMessage = String(localized: "\(removal.name) removed.")
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Formatting

    private func launchKind(_ launch: ACPClient.Launch) -> String {
        switch launch {
        case .binary: "binary"
        case .npx: "npx"
        case .uvx: "uvx"
        case .custom: "custom"
        }
    }

    private func modelSummary(_ spec: ACPClientSpec?) -> String {
        guard let spec else { return String(localized: "Default (agent-chosen)") }
        if let options = spec.modelOptions, !options.isEmpty {
            return options.map { $0.name.isEmpty ? $0.value : $0.name }.joined(separator: ", ")
        }
        return spec.models.isEmpty ? String(localized: "Default (agent-chosen)") : spec.models.joined(separator: ", ")
    }
}

struct AgentSettingsRemoval: Identifiable {
    enum Kind {
        case client(AgentClientID)
        case antigravity(path: String)
    }

    let id = UUID()
    let kind: Kind
    let name: String
    let message: String
}

extension View {
    /// Material capsule used for Agent settings progress and result messages.
    func agentStatusCapsule() -> some View {
        font(.system(size: ClaudeTheme.size(12)))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .padding(.bottom, 16)
    }

    /// Presents the agent install, account and editor sheets for `sheet`.
    func agentSettingsSheets(
        sheet: Binding<AgentSettingsSheet?>,
        onMessage: @escaping (String) -> Void,
        onError: @escaping (String) -> Void
    ) -> some View {
        modifier(AgentSettingsSheetsModifier(sheet: sheet, onMessage: onMessage, onError: onError))
    }
}

private struct AgentSettingsSheetsModifier: ViewModifier {
    @Environment(AppState.self) private var appState
    @Binding var sheet: AgentSettingsSheet?
    let onMessage: (String) -> Void
    let onError: (String) -> Void

    func body(content: Content) -> some View {
        content.sheet(item: $sheet, onDismiss: {
            Task { await appState.handleAgentClientManagerRevisionChange() }
        }) { sheet in
            let manager = appState.agentClientManager
            switch sheet {
            case .install(let target, let installed, let initial):
                AgentClientVersionSheet(target: target, installedVersion: installed, initialVersion: initial) { result in
                    switch result {
                    case .success(let title): onMessage(String(localized: "Installed \(title)."))
                    case .failure(let error): onError(error.localizedDescription)
                    }
                }
            case .signIn(let clientID, let account):
                AgentClientAccountSheet(manager: manager, clientID: clientID, account: account, completion: onMessage)
            case .signOut(let clientID):
                AgentClientAccountSheet(manager: manager, clientID: clientID, signingOut: true, completion: onMessage)
            case .addAccount(let clientID):
                AgentClientAccountSheet(manager: manager, clientID: clientID, adding: true, completion: onMessage)
            case .accounts(let clientID):
                AgentClientAccountsSheet(manager: manager, clientID: clientID)
            case .edit(let profile):
                AgentClientEditorSheet(manager: manager, profile: profile, completion: onMessage)
            case .catalog:
                AgentClientCatalogSheet()
                    .frame(width: 640, height: 600)
            }
        }
    }
}
