import RxCodeChatKit
import AgentManagementUI
import RxAgentClients
import RxAgentCore
import RxCodeCore
import SwiftUI

/// Account header at the top of the composer's model popover. Shows the active
/// account for the selected agent and switches accounts in place; when the agent
/// is not ready it shows what's missing with a single action.
struct ComposerAccountSection: View {
    @Environment(AppState.self) private var appState
    @Environment(SettingsNavigation.self) private var settingsNavigation: SettingsNavigation?
    @Environment(\.openSettings) private var openSettings

    let provider: RxCodeCore.AgentProvider
    let model: String
    /// Closes the popover and optionally presents a sheet.
    let present: (AgentSettingsSheet?) -> Void
    let onError: (String) -> Void

    @State private var hovering = false
    @State private var checkedClientID: AgentClientID?

    private var manager: AgentClientManager { appState.agentClientManager }

    static func supports(_ provider: RxCodeCore.AgentProvider) -> Bool {
        provider == .claudeCode || provider == .codex || provider == .acp
    }

    private var clientID: AgentClientID? {
        guard Self.supports(provider) else { return nil }
        let acpID = provider == .acp ? appState.acpSelectionParts(for: model)?.clientId : nil
        if provider == .acp, acpID == nil { return nil }
        return appState.sdkClientID(for: provider, acpClientID: acpID)
    }

    private var clientName: String {
        guard let clientID else { return String(localized: "Agent") }
        switch clientID {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Google Antigravity"
        default:
            let profile = manager.profiles.first {
                AgentClientID.acp($0.id) == clientID
                    || $0.installation.registryID.map { AgentClientID.acp($0) } == clientID
            }
            return profile?.installation.name ?? String(localized: "Agent")
        }
    }

    enum AccountDisplay {
        case show, wait, recheck
    }

    static func display(
        for state: AgentClientReadiness.State, loaded: Bool, refreshing: Bool, checked: Bool
    ) -> AccountDisplay {
        // Installation can arrive before the SDK finishes checking the login.
        switch state {
        case .notInstalled: return loaded ? .show : .wait
        case .authRequired:
            if refreshing { return .wait }
            return checked && loaded ? .show : .recheck
        default: return .show
        }
    }

    var body: some View {
        if let clientID {
            let readiness = manager.readiness(for: clientID)
            let display = Self.display(
                for: readiness.state, loaded: manager.hasLoaded,
                refreshing: manager.isRefreshing, checked: checkedClientID == clientID
            )
            VStack(alignment: .leading, spacing: 0) {
                if display == .show {
                    Group {
                        if readiness.state == .ready {
                            readyChip(readiness, clientID: clientID)
                        } else {
                            attentionChip(readiness, clientID: clientID)
                        }
                    }
                    .padding(.top, 10)
                    .padding(.horizontal, 12)
                }
            }
            .task(id: clientID) {
                if display == .recheck {
                    await appState.refreshAgentClientsFromView(checkUpdates: false)
                    await appState.syncFromAgentClientManager()
                }
                guard !Task.isCancelled else { return }
                checkedClientID = clientID
            }
        }
    }

    /// Shared capsule look for the account chip. Sized to its content so it
    /// never widens the popover and stays a small, deliberate click target.
    private func chip<Content: View>(tint: Color? = nil, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 5) { content() }
            .font(.caption.weight(.medium))
            .padding(.leading, 3)
            .padding(.trailing, 8)
            .padding(.vertical, 3)
            .background(
                Capsule().fill((tint ?? .primary).opacity(hovering ? 0.16 : (tint == nil ? 0.07 : 0.12)))
            )
            .contentShape(Capsule())
    }

    // MARK: - Ready

    private func readyChip(_ readiness: AgentClientReadiness, clientID: AgentClientID) -> some View {
        let accountName = readiness.activeAccountName ?? String(localized: "Default")
        let identity = readiness.activeAccountIdentity.flatMap { $0.contains("@") ? $0 : nil }
        let detail = [clientName, identity ?? (readiness.isSignedIn ? String(localized: "Signed in") : nil)]
            .compactMap { $0 }
            .joined(separator: " · ")
        let supportsAccounts = clientID != .antigravity

        let label = chip {
            AgentAccountAvatar(name: accountName, size: 16)
            Text(verbatim: accountName)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 160)
                .fixedSize(horizontal: true, vertical: false)
            if supportsAccounts {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
        }

        return Group {
            if supportsAccounts {
                Menu {
                    Section(detail) {
                        AgentAccountMenuContent(
                            clientID: clientID, clientName: clientName,
                            onReconnect: { present(.signIn(clientID, account: $0)) },
                            onAdd: { present(.addAccount(clientID)) },
                            onManage: { present(.accounts(clientID)) },
                            onError: onError
                        )
                    }
                } label: {
                    label
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
                .help("Switch \(clientName) account")
                .accessibilityLabel("\(clientName) account")
                .accessibilityValue(accountName)
                .accessibilityIdentifier("composer-account-menu")
            } else {
                label
                    .fixedSize()
                    .help(detail)
                    .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: - Needs Attention

    private func attentionChip(_ readiness: AgentClientReadiness, clientID: AgentClientID) -> some View {
        let info = attentionInfo(readiness.state)
        return Button {
            perform(readiness.state, clientID: clientID)
        } label: {
            chip(tint: info.tint) {
                Group {
                    if readiness.state == .authenticating {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: info.icon)
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                .foregroundStyle(info.tint)
                .frame(width: 16, height: 16)
                Text(verbatim: info.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(info.action)
                    .foregroundStyle(info.tint)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .buttonStyle(.plain)
        // The title shortens when the machine menu shares the row.
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help(clientName)
        .accessibilityIdentifier("composer-account-action")
    }

    private func attentionInfo(_ state: AgentClientReadiness.State) -> (icon: String, title: String, action: LocalizedStringKey, tint: Color) {
        switch state {
        case .notInstalled:
            ("arrow.down.circle.fill", String(localized: "Not installed"), "Install…", ClaudeTheme.accent)
        case .incompleteConfiguration:
            ("wrench.and.screwdriver.fill", String(localized: "Configuration incomplete"), "Configure…", ClaudeTheme.statusWarning)
        case .authRequired:
            ("person.crop.circle.badge.exclamationmark", String(localized: "Sign-in required"), "Sign In…", ClaudeTheme.statusWarning)
        case .authExpired:
            ("clock.badge.exclamationmark", String(localized: "Session expired"), "Sign In…", ClaudeTheme.statusWarning)
        case .authenticating:
            ("person.crop.circle", String(localized: "Signing in…"), "View…", ClaudeTheme.statusRunning)
        case .disabled:
            ("pause.circle.fill", String(localized: "Disabled in Settings"), "Settings…", .gray)
        case .ready:
            ("checkmark.circle.fill", String(localized: "Ready"), "Accounts…", ClaudeTheme.statusSuccess)
        }
    }

    private func perform(_ state: AgentClientReadiness.State, clientID: AgentClientID) {
        switch state {
        case .notInstalled:
            let target: AgentClientInstallTarget = clientID == .antigravity
                ? .antigravity
                : .client(clientID, name: clientName)
            present(.install(target, installedVersion: nil, initialVersion: nil))
        case .incompleteConfiguration, .disabled:
            present(nil)
            if let settingsNavigation {
                settingsNavigation.open(.agent, section: nil, using: openSettings)
            } else {
                openSettings()
            }
        case .authRequired, .authExpired, .authenticating, .ready:
            present(.signIn(clientID, account: nil))
        }
    }
}
