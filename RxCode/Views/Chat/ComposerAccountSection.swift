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

    var body: some View {
        if let clientID {
            let readiness = manager.readiness(for: clientID)
            if manager.hasLoaded || readiness.state != .notInstalled {
                Group {
                    if readiness.state == .ready {
                        readyRow(readiness, clientID: clientID)
                    } else {
                        attentionRow(readiness, clientID: clientID)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)
            }
        }
    }

    // MARK: - Ready

    @ViewBuilder
    private func readyRow(_ readiness: AgentClientReadiness, clientID: AgentClientID) -> some View {
        let accountName = readiness.activeAccountName ?? String(localized: "Default")
        let subtitle = readiness.activeAccountIdentity
            ?? (readiness.isSignedIn ? String(localized: "\(clientName) · Signed in") : clientName)
        let supportsAccounts = clientID != .antigravity

        let label = HStack(spacing: 10) {
            AgentAccountAvatar(name: accountName, size: 28)
                .overlay(alignment: .bottomTrailing) {
                    Circle()
                        .fill(ClaudeTheme.statusSuccess)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                        .offset(x: 1, y: 1)
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: accountName)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if supportsAccounts {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(hovering && supportsAccounts ? 0.09 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))

        if supportsAccounts {
            Menu {
                AgentAccountMenuContent(
                    clientID: clientID, clientName: clientName,
                    onReconnect: { present(.signIn(clientID, account: $0)) },
                    onAdd: { present(.addAccount(clientID)) },
                    onManage: { present(.accounts(clientID)) },
                    onError: onError
                )
            } label: {
                label
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .help("Switch \(clientName) account")
            .accessibilityLabel("\(clientName) account")
            .accessibilityValue(accountName)
            .accessibilityIdentifier("composer-account-menu")
        } else {
            label
                .accessibilityElement(children: .combine)
        }
    }

    // MARK: - Needs Attention

    private func attentionRow(_ readiness: AgentClientReadiness, clientID: AgentClientID) -> some View {
        let info = attentionInfo(readiness.state)
        return HStack(spacing: 10) {
            Image(systemName: info.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(info.tint)
                .frame(width: 28, height: 28)
                .background(Circle().fill(info.tint.opacity(0.15)))
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: info.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: clientName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if readiness.state == .authenticating {
                ProgressView().controlSize(.small)
            } else {
                Button(info.action) { perform(readiness.state, clientID: clientID) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("composer-account-action")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(info.tint.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(info.tint.opacity(0.22), lineWidth: 1))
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
