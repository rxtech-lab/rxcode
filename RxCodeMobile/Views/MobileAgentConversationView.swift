import AgentManagementUI
import RxAgentManagement
import Combine
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

// MARK: - Conversation

/// Hosts supply data and actions. The navigation, transcript, composer and sheets
/// stay in the same hierarchy while a conversation is loading or streaming.
struct MobileAgentConversationView: View {
    struct Paired {
        let agent: AgentHubAgent
        let onDelete: () -> Void
        let onBack: () -> Void
        let onPair: () -> Void
        let onOpenRemote: () -> Void
    }

    enum Source {
        case paired(Paired)
        case runtime(MobileRuntimeAgentSource)
    }

    @Environment(\.jsonUIChatHost) private var inheritedChatHost
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let source: Source
    @State private var startedSessionID: String?
    @State private var showingActions = false
    @State private var pendingAction: MobileAgentAction?
    @State private var confirmsClear = false

    private var paired: Paired? {
        guard case .paired(let host) = source else { return nil }
        return host
    }

    private var runtime: MobileRuntimeAgentSource? {
        guard case .runtime(let host) = source else { return nil }
        return host
    }

    private var sessionID: String? {
        runtime?.contact.id ?? paired?.agent.primarySessionId ?? startedSessionID
    }

    private var menu: MobileAgentMenu {
        switch source {
        case .paired(let host): .init(agent: host.agent, state: state, hasSession: sessionID != nil)
        case .runtime(let host):
            .init(contact: host.contact, canStart: host.input.actions.canStart, activity: host.input.actions.activity)
        }
    }

    var body: some View {
        let menu = menu
        let identity = menu.identity
        // This key is local to the draft. Only a real session may subscribe to the Mac.
        let key = sessionID ?? "agent-draft:\(identity.profile.id)"
        MobileChatView(sessionID: key, showsThreadToolbar: false, agentIdentity: identity,
                       onAgentSessionStarted: sessionID == nil ? { startedSessionID = $0 } : nil,
                       attachmentAgent: paired?.agent, runtimeAgent: runtime)
            .id(key)
            .environment(\.isAgentConversation, true)
            .environment(\.showsTranscriptMessageSlider, false)
            .environment(\.agentAppDestination, { id, _ in
                AnyView(MobileAgentApps(owner: menu.appOwner, selected: id, runtime: runtime?.contact))
            })
            // A remote runtime's chat brings its own terminals.
            .modifier(PairedAgentTerminals(agentID: paired?.agent.id, sessionID: sessionID))
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden()
            .toolbar {
                MobileAgentToolbar(onBack: back) {
                    MobileAgentTitleButton(name: identity.profile.displayName, onOpen: { showingActions = true }) {
                        identity.avatar.clipShape(Circle())
                    }
                    .disabled(!menu.canOpen)
                }
                trailingControls
            }
            // Present outside the toolbar so message updates never reset a scrolled list.
            .sheet(isPresented: $showingActions, onDismiss: performSelection) {
                MobileAgentActionsSheet(menu: menu, sessionID: sessionID, runtimeActions: runtime?.input.actions) { action in
                    pendingAction = action
                    showingActions = false
                }
                .equatable()
            }
            .environment(\.jsonUIChatHost, runtime == nil ? state.pairedChatHost(session: sessionID, agent: paired?.agent.id) : inheritedChatHost)
            .modifier(MobileAgentSessionControls(agent: paired?.agent, sessionID: sessionID,
                startedSessionID: $startedSessionID, confirmsClear: $confirmsClear))
            .onChange(of: runtime?.contact.isConnected) {
                if runtime?.contact.isConnected == false {
                    pendingAction = nil
                    showingActions = false
                }
            }
    }

    private func back() {
        if let paired { paired.onBack() }
        else { MobileHaptics.buttonTap(); dismiss() }
    }

    @ToolbarContentBuilder private var trailingControls: some ToolbarContent {
        if let agent = paired?.agent {
            ToolbarItem(placement: .topBarTrailing) {
                RuntimeDestinationPicker(agent: agent.profile, config: agent.profile.agent) {
                    guard let id = agent.profile.petLookId, MobilePetPreset(rawValue: id) == nil else { return nil }
                    return agent.petSpritePNG ?? agent.avatarPNG
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if let host = runtime, host.contact.canChat {
                MobileCallButton(name: host.contact.name, canCall: host.input.actions.canCall, dial: host.input.actions.call)
            } else if let agent = paired?.agent, agent.capacities?.contains("voiceChat") != false,
                      let desktop = state.activePairedDesktop, desktop.voiceCalls?.supports(.phone) == true,
                      let sessionID, let session = state.sessionSummary(sessionID: sessionID),
                      !session.isArchived, let provider = session.voiceProvider {
                MobileVoiceCallButton(target: .init(
                    conversation: .thread(projectID: session.projectId, sessionID: session.id,
                                          provider: provider, workspaceID: session.voiceWorkspaceID),
                    title: session.title, agentProfileID: agent.id
                ), name: agent.profile.displayName, desktop: desktop, agent: agent)
            }
        }
    }

    // Only actions that leave the menu wait for the sheet to finish dismissing.
    private func performSelection() {
        defer { pendingAction = nil }
        guard let item = pendingAction, menu.canOpen else { return }
        if let host = runtime {
            if item == .newConversation, host.input.actions.canStart { host.input.actions.newConversation() }
        } else if let paired {
            switch item {
            case .viewScreen:
                if paired.agent.capacities?.contains("remoteDesktop") != false && state.agentHub.remoteAccess.allowsViewing {
                    state.showingAgentScreen = true
                }
            case .clearMessages: confirmsClear = true
            case .delete: paired.onDelete()
            case .pairRuntime: paired.onPair()
            case .openMac(let desktop):
                Task {
                    await state.switchPairedDesktop(desktop)
                    paired.onOpenRemote()
                }
            case .newConversation: break
            }
        }
    }
}

/// Paired session updates never use a profile ID supplied by a different host.
private struct MobileAgentSessionControls: ViewModifier {
    @EnvironmentObject private var state: MobileAppState
    let agent: AgentHubAgent?
    let sessionID: String?
    @Binding var startedSessionID: String?
    @Binding var confirmsClear: Bool

    func body(content: Content) -> some View {
        content
            .agentMessageDeletion(conversationID: sessionID, enabled: agent != nil && state.isPaired && sessionID != nil) {
                [peer = state.pairedDesktopPubkey, sessionID] deletion in
                guard agent != nil, let sessionID, state.pairedDesktopPubkey == peer else { throw CancellationError() }
                let result = try await state.performAgentRequest(.init(
                    operation: .deleteMessage, messageDeletion: deletion,
                    messageSessionID: state.resolveSessionID(sessionID)
                ))
                if state.pairedDesktopPubkey == peer {
                    state.applyAgentMessageDeletion(deletion, session: result.sessionID ?? sessionID)
                }
            }
            .confirmClearingAgentMessages(isPresented: $confirmsClear, agentName: agent?.profile.displayName ?? "") {
                guard let agent else { return }
                var request = AgentRequestPayload(operation: .clearMessages, agentID: agent.id)
                request.previousMessageClearID = agent.profile.lastMessageClearID
                _ = try await state.performAgentRequest(request)
                state.agentOutbox.removeAll(for: agent.id)
                startedSessionID = nil
            }
            .onChange(of: agent?.profile.lastMessageClearID) { startedSessionID = nil }
            .onChange(of: agent.flatMap { state.agentOutbox.conversations[$0.id] }) { _, session in
                if let session { startedSessionID = session }
            }
            .onChange(of: agent?.primarySessionId) { _, id in
                if id != nil { startedSessionID = nil }
            }
    }
}

/// The terminals of an agent on the paired Mac.
private struct PairedAgentTerminals: ViewModifier {
    @EnvironmentObject private var state: MobileAppState
    let agentID: UUID?
    let sessionID: String?

    @ViewBuilder func body(content: Content) -> some View {
        if let agentID, let sessionID {
            content.agentTerminals(
                conversation: state.agentHub.supportsTerminals == true ? sessionID : nil,
                isActive: state.isSessionStreaming(sessionID)
                    || state.agentHub.jobs(for: agentID).contains { $0.isAssignment && $0.status.isActive }
            ) { command in
                try await state.agentTerminals.perform(command, sessionID: sessionID, state: state)
            }
        } else {
            content
        }
    }
}
