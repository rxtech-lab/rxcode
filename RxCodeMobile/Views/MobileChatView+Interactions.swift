import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import UIKit

/// Paired Agent conversations already have a host-backed deletion handler.
/// Project threads and direct runtimes only remove prompts from this device.
struct MobileSentMessageDeletion: ViewModifier {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.isAgentConversation) private var isAgentConversation
    let source: any MobileChatSource
    let sessionID: String

    func body(content: Content) -> some View {
        if isAgentConversation && source.runtimePromptDeletions == nil {
            content
        } else {
            let peer = source.peer
            content.localSentMessageDeletion(conversationID: "\(peer)/\(sessionID)", enabled: source.canDeleteSentMessages) { id in
                guard source.peer == peer, source.canDeleteSentMessages,
                      source.messages.contains(where: { $0.id == id && $0.isSentUserMessage })
                else { throw MobileAgentRequestError.failed(String(localized: "This message is unavailable.")) }
                if let runtime = source.runtimePromptDeletions {
                    try runtime.delete(id)
                } else {
                    state.applyAgentMessageDeletion(.init(messageID: id), session: state.resolveSessionID(sessionID))
                }
            }
        }
    }
}

extension MobileChatView {
    func respondToConfirmation(_ confirmation: PendingConfirmationPayload, confirmed: Bool) {
        if confirmed && confirmation.isDestructive {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        } else {
            MobileHaptics.buttonTap()
        }
        presentedConfirmation = nil
        Task {
            do {
                try await state.respondToConfirmation(id: confirmation.id, confirmed: confirmed)
            } catch {
                MobileHaptics.connectionError()
                confirmationError = String(localized: "Couldn’t send your decision to your Mac. Tap Review to retry.")
            }
        }
    }

    func respondToPermission(_ confirmation: PendingConfirmationPayload, _ decision: MobilePermissionDecision) async -> Bool {
        do {
            try await source.decide(confirmation.id, decision: decision)
            return true
        } catch {
            MobileHaptics.connectionError()
            confirmationError = !usesRuntime
                ? String(localized: "Couldn’t send your decision to your Mac. Reconnect and try again.")
                : error.localizedDescription
            return false
        }
    }

    // MARK: - Replies and tapbacks

    /// Swipe or menu Reply quotes a bubble above the composer; a tapback is
    /// sent to the agent right away.
    var agentConversationActions: AgentConversationActions {
        if let runtimeAgent {
            return AgentConversationActions(reply: { text in
                MobileHaptics.buttonTap()
                withAnimation(.snappy(duration: 0.2)) {
                    runtimeAgent.input.replyQuote.wrappedValue = AgentMessageMarkup.quote(text)
                }
            }, react: runtimeAgent.input.react.map { react in
                { tapback, text, ownMessageID in
                    MobileHaptics.buttonTap()
                    react(tapback, text, ownMessageID)
                }
            })
        }
        return AgentConversationActions(
            reply: { text in
                MobileHaptics.buttonTap()
                withAnimation(.snappy(duration: 0.2)) { agentReplyQuote = AgentMessageMarkup.quote(text) }
            },
            react: { tapback, text, ownMessageID in
                MobileHaptics.buttonTap()
                let message = AgentMessageMarkup.tapback(tapback, on: text, ownMessageID: ownMessageID)
                Task {
                    if !(await state.sendUserMessage(message, sessionID: sessionID)) {
                        MobileHaptics.connectionError()
                        tapbackError = String(localized: "Your reaction didn’t reach your Mac. Reconnect and try again.")
                    }
                }
            }
        )
    }
}
