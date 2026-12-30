import RxCodeCore
import RuntimeProtocol
import RxCodeChatKit
import RxCodeSync
import SwiftUI

struct MobileAgentComposer<Content: View>: View {
    let quote: String?
    let clearQuote: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 6) {
            if let quote {
                AgentReplyComposerPreview(quote: quote) {
                    MobileHaptics.buttonTap()
                    withAnimation(.snappy(duration: 0.2)) { clearQuote() }
                }
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            content()
        }
        .animation(.snappy(duration: 0.2), value: quote)
    }
}

/// Keep draft edits local so typing does not rebuild the transcript or refresh
/// its collection view cells. Runtime drafts stay with their host until delivery.
struct MobileChatComposer: View {
    @Environment(\.isAgentConversation) private var isAgentConversation
    @EnvironmentObject private var state: MobileAppState
    @Environment(MobileCloudState.self) private var cloud
    let sessionID: String
    let attachment: MobileAgentAttachmentDraft
    let attachmentAgent: AgentHubAgent?
    @Binding var replyQuote: String?
    let isStreaming: Bool
    let onSend: (String, [UUID], [String]) async -> Bool
    let onStop: () -> Void
    let onResume: (() -> Void)?
    var runtimeChat: MobileRuntimeChatSource?
    var runtimeAgent: RemoteAgentInput?
    var isFirstMessage = false
    @State private var text = ""
    @State private var selectedProjectMentions: [ProjectMentionSelection] = []
    @State private var deliveryFailed = false

    private var usesRuntime: Bool { runtimeChat != nil || runtimeAgent != nil }

    private var draftKey: MobileAgentDraftStore.Key? {
        guard let account = cloud.projectSearchAccountID else { return nil }
        if let runtimeAgent, runtimeAgent.draftReady {
            return .runtime(account, sessionID, runtimeAgent.draftConversationID)
        }
        guard let attachmentAgent, !state.pairedDesktopPubkey.isEmpty else { return nil }
        return .paired(account, state.pairedDesktopPubkey, attachmentAgent.id, attachmentAgent.profile.lastMessageClearID)
    }

    private var projectCandidates: [ProjectMentionCandidate] {
        guard !usesRuntime, cloud.projectSearchAccountID == nil else { return [] }
        return ProjectMentionCandidate.from(projects: state.projects, scopeID: state.pairedDesktopPubkey)
    }

    var body: some View {
        MobileAgentComposer(quote: isAgentConversation ? replyQuote : nil, clearQuote: { replyQuote = nil }) {
            if let notice = runtimeAgent?.composerNotice { MobileAgentNoticeView(notice: notice) }
            MobileInputBar(
                text: draft, isStreaming: isStreaming, onSend: send,
                onStop: onStop, onResume: onResume, canSendWithoutText: !usesRuntime && attachment.hasAttachments,
                clearsTextOnSend: !usesRuntime,
                attachmentDraft: attachmentAgent == nil || usesRuntime ? nil : attachment,
                projectCandidates: projectCandidates, projectSearchAccountID: usesRuntime ? nil : cloud.projectSearchAccountID,
                selectedProjectMentions: $selectedProjectMentions,
                messageHistory: isAgentConversation ? {
                    ComposerMessageHistory.agentMessages(in: runtimeAgent?.messages ?? state.messages(sessionID: sessionID))
                } : nil, sendEnabled: runtimeAgent?.canSend ?? runtimeChat?.canSend ?? true,
                fieldIdentifier: isFirstMessage ? "agent-first-message-composer" : "chat-input"
            )
        }
        .modifier(MobileAgentDraftPersistence(key: draftKey, text: draft, attachments: attachment,
            projects: $selectedProjectMentions, quote: $replyQuote, pending: attachment.pending?.draftID))
        .mobileAttachmentFeedback(attachment)
        .alert("Could Not Send Message", isPresented: $deliveryFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your draft is saved in the composer. Reconnect to your Mac to send it.")
        }
    }

    private func send(_ message: String) {
        let key = draftKey
        if let runtimeAgent {
            let id = UUID()
            if let key {
                MobileAgentDraftStore.flights.begin(id, for: key)
                MobileAgentDraftStore.shared.save(.init(text: draft.wrappedValue, quote: replyQuote), for: key, delivery: id)
            }
            Task {
                let sent = await runtimeAgent.submitDraft(message)
                guard let key else { return }
                if sent { MobileAgentDraftStore.shared.finish(id, for: key) }
                MobileAgentDraftStore.flights.end(id, for: key)
            }
            return
        }
        if runtimeChat != nil {
            Task { _ = await onSend(message, [], []) }
            return
        }
        let quote = isAgentConversation ? replyQuote : nil
        let reconciled = ProjectMentionMatcher.reconcileSelections(selectedProjectMentions, in: message)
        let projectIDs = reconciled.filter { $0.scope == .macWorkspace }.compactMap(\.uuid)
        let cloudProjectIDs = reconciled.filter {
            $0.scope == .flowcyAccount && $0.scopeID == cloud.projectSearchAccountID
        }.map(\.id)
        selectedProjectMentions = []
        let recipient = cloud.projectSearchAccountID.flatMap { account in
            if let attachmentAgent {
                return ShareDestination.paired(attachmentAgent, state.pairedDesktopPubkey).id(account: account)
            }
            return nil
        }
        if !attachment.files.isEmpty, let agent = attachmentAgent {
            // The message moves into the transcript as a pending bubble,
            // which reports progress and offers a retry if it fails.
            if quote != nil { withAnimation(.snappy(duration: 0.2)) { replyQuote = nil } }
            let caption = quote.map { AgentMessageMarkup.reply(to: $0, text: message) } ?? message
            let saved = MobileAgentDraftStore.Draft(text: message, files: attachment.files, projects: reconciled, quote: quote)
            Task {
                do {
                    _ = try await attachment.send(caption: caption, to: agent, referencedProjectIDs: projectIDs,
                                                  referencedCloudProjectIDs: cloudProjectIDs, in: state,
                                                  draftKey: key, draft: saved)
                    if let recipient { ShareDestination.donate(recipient) }
                } catch { /* The pending bubble offers retry. */ }
            }
            return
        }
        if quote != nil { withAnimation(.snappy(duration: 0.2)) { replyQuote = nil } }
        Task {
            if !(await onSend(quote.map { AgentMessageMarkup.reply(to: $0, text: message) } ?? message, projectIDs, cloudProjectIDs)), isAgentConversation {
                text = text.isEmpty ? message : message + "\n" + text
                selectedProjectMentions = reconciled
                replyQuote = quote
                deliveryFailed = true
                MobileHaptics.connectionError()
            } else if let recipient {
                ShareDestination.donate(recipient)
            }
        }
    }

    private var draft: Binding<String> {
        if let runtimeAgent { return runtimeAgent.text }
        guard let runtimeChat else { return $text }
        return Binding(get: { runtimeChat.draft }, set: { runtimeChat.draft = $0 })
    }
}

private struct MobileAgentNoticeView: View {
    let notice: MobileAgentNotice

    var body: some View {
        Group {
            switch notice {
            case .connection(let message, let reconnect):
                HStack {
                    Text(message).foregroundStyle(.secondary)
                    if let reconnect {
                        Button("Retry", systemImage: "arrow.clockwise") {
                            MobileHaptics.buttonTap()
                            reconnect()
                        }
                    }
                }
                .accessibilityIdentifier("agent-connection-notice")
            case .reconnecting:
                Label("Reconnecting…", systemImage: "network.slash")
            case .missingProvider(let client):
                Label("Install \(client) on this runtime to continue.", systemImage: "exclamationmark.triangle")
            case .retry(let retry):
                Button("Retry Message", systemImage: "arrow.clockwise") {
                    MobileHaptics.buttonTap()
                    retry()
                }.buttonStyle(.glass)
            case .awaitingApproval:
                Label("Waiting for an authorized device to respond.", systemImage: "hand.raised")
            }
        }
        .font(.footnote)
    }
}
