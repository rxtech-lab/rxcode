import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// Keep the approval tied to the run that requested it, even when it is
/// presented in the delegating agent's conversation.
struct RuntimeChatApproval: Equatable {
    struct Scope: Equatable {
        let machine: String
        let owner: UUID

        init?(machine: String, owner: UUID, status: RuntimeStatus?) {
            guard let status, status.allows(.conversations), status.allows(.subagents),
                  status.allows(.approvals) else { return nil }
            self.machine = machine
            self.owner = owner
        }
    }

    let runID: UUID
    let prompt: RuntimeApproval
    let scope: Scope?
    let source: String?

    init?(_ run: RuntimeRun, scope: Scope? = nil, source: String? = nil) {
        guard let prompt = run.pending else { return nil }
        runID = run.id
        self.prompt = prompt
        self.scope = scope
        self.source = source
    }

    static func next(in summaries: [RuntimeConversation], scope: Scope, now: Date = .now) -> Self? {
        // Only inspect current heads. Earlier turns may already have been answered.
        let waiting = AgentPage.subagents.conversations(for: scope.owner, in: summaries).filter {
            $0.latest.phase == .waiting && ($0.latest.pending?.expires ?? .distantPast) > now
        }
        guard let first = waiting.last else { return nil } // Summaries are newest first.
        let title = first.title.isEmpty ? String(localized: "Subagent", bundle: .module)
            : String(localized: "Subagent · \(first.title)", bundle: .module)
        return Self(first.latest, scope: scope, source: title)
    }

    func decision(allow: Bool) -> RuntimeCommand {
        .decide(runID, approval: prompt.id, allow: allow)
    }
}

/// Actions for the host app's existing agent header. The runtime owns the run,
/// its approval queue, and the sheets which need the conversation timeline.
public struct RemoteAgentChatActions {
    public let activity: AgentActivity
    public let canStart: Bool
    public let canCall: Bool
    public let call: () -> Void
    public let newConversation: () -> Void
    public let history: () -> Void
    public let subagents: (() -> Void)?
    public let memory: (() -> Void)?
    public let schedules: (() -> Void)?
    public let hooks: (() -> Void)?
}

extension RuntimeRun {
    /// Only the submitted message and the client's public text belong in a
    /// personal chat. Tool names, decisions and lifecycle events stay in history.
    nonisolated var agentMessages: [ChatMessage] {
        var prompt = ChatMessage(id: submission.id, role: .user,
            blocks: [.text(submission.prompt, id: submission.id.uuidString)], timestamp: created)
        if isPersonalAgentMessage {
            // The host acknowledged delivery. Older hosts have no read clock,
            // but provider output or an approval still proves the prompt was read.
            prompt.agentHasRead = agentReadAt != nil || phase == .completed || phase == .waiting
                || pending != nil || events.contains {
                    $0.kind == .text || $0.tool != nil || $0.kind == .decision
                }
            prompt.agentReadAt = agentReadAt
        }
        var text = ""
        var separated = false
        for event in events {
            if event.kind == .text {
                if separated && !text.isEmpty { text += "\n\n" }
                text += event.text
                separated = false
            } else if event.kind == .tool {
                separated = true
            }
        }
        if phase == .failed {
            if !text.isEmpty { text += "\n\n" }
            text += failure ?? String(localized: "The agent couldn’t complete this request.", bundle: .module)
        }
        guard !text.isEmpty else { return [prompt] }
        // The runtime has already selected visible deltas. Keep the streaming
        // state on the bridge so the local private-reasoning filter leaves them visible.
        let reply = ChatMessage(id: id, role: .assistant, blocks: [.text(text, id: id.uuidString)],
            isResponseComplete: !phase.active, timestamp: created, isError: phase == .failed)
        return [prompt, reply]
    }

    nonisolated var agentActivity: AgentActivity {
        if pending != nil || phase == .waiting { return .waiting }
        if phase.active { return .working }
        return phase == .failed ? .failed : .idle
    }
}

#if os(iOS)
/// The mobile app owns the same conversation layout throughout connection and sync.
public struct RemoteAgentInput {
    public let actions: RemoteAgentChatActions
    public let messages: [ChatMessage]
    public let approval: RuntimeApproval?
    public let approvalSource: String?
    public let decide: ((Bool) -> Void)?
    public let offline: Bool
    public let busy: Bool
    public let connectionNotice: String?
    public let reconnect: (() -> Void)?
    public let missingProvider: String?
    public let retry: (() -> Void)?
    public let text: Binding<String>
    public let replyQuote: Binding<String?>
    public let isStreaming: Bool
    public let canSend: Bool
    public let send: (String) -> Void
    public let react: ((AgentTapback?, String, UUID?) -> Void)?
    public let stop: () -> Void
}

extension EnvironmentValues {
    @Entry var runtimeAgentChat: (@MainActor (RemoteAgentContact, RemoteAgentInput) -> AnyView)?
}

extension View {
    public func remoteAgentChat<Chat: View>(
        @ViewBuilder _ chat: @escaping @MainActor (RemoteAgentContact, RemoteAgentInput) -> Chat
    ) -> some View {
        environment(\.runtimeAgentChat, { AnyView(chat($0, $1)) })
    }
}
#endif

/// Uses the same agent conversation surfaces with a host-specific send handler.
/// No window selection, attachments or draft from an open project can leak here.
struct RuntimePersonalChat<Accessory: View>: View {
    let contact: RemoteAgentContact
    let actions: RemoteAgentChatActions
    let messages: [ChatMessage]
    let isStreaming: Bool
    let canSend: Bool
    let pendingSubmission: RuntimeSubmission?
    private var retryPrompt: String? { pendingSubmission?.prompt }
    let approval: RuntimeApproval?
    let approvalSource: String?
    let decide: ((Bool) -> Void)?
    let offline: Bool
    let busy: Bool
    let connectionNotice: String?
    let reconnect: (() -> Void)?
    let missingProvider: String?
    let send: (String) async -> Bool
    let stop: () -> Void
    @ViewBuilder var accessory: () -> Accessory

    // History can confirm a submission even when the direct reply was lost.
    // Clear only that exact draft, never a replacement typed during the wait.
    private func reconcileDraft(_ previous: RuntimeSubmission?, _ current: RuntimeSubmission?) {
        guard current == nil, let previous, messages.contains(where: { $0.id == previous.id && $0.role == .user })
        else { return }
        #if os(macOS)
        if window.inputText == previous.prompt { window.inputText = "" }
        #else
        if messageText(draft) == previous.prompt {
            draft = ""
            replyQuote = nil
        }
        #endif
    }

    private var reaction: ((AgentTapback?, String, UUID?) -> Void)? {
        guard canSend, retryPrompt == nil else { return nil }
        return { tapback, text, ownMessageID in
            let message = AgentMessageMarkup.tapback(tapback, on: text, ownMessageID: ownMessageID)
            Task { _ = await send(message) }
        }
    }

    @ViewBuilder
    private var controls: some View {
        accessory()
        if let retryPrompt, canSend {
            HStack {
                Text("Delivery unconfirmed.").font(.callout).foregroundStyle(.secondary)
                Button("Retry Message", systemImage: "arrow.clockwise") {
                    Task {
                        guard await send(retryPrompt) else { return }
                        #if os(macOS)
                        if window.inputText == retryPrompt { window.inputText = "" }
                        #else
                        if messageText(draft) == retryPrompt {
                            draft = ""
                            replyQuote = nil
                        }
                        #endif
                    }
                }
            }
            .padding(8)
        }
    }

    #if os(macOS)
    @State private var window = WindowState()
    @State private var bridge = ChatBridge()

    var body: some View {
        ChatView(showsStatusLine: false, inputAccessory: { EmptyView() }, aboveInputAccessory: { controls })
            .environment(window)
            .environment(bridge)
            .environment(\.isAgentConversation, true)
            .environment(\.showsTranscriptMessageSlider, false)
            .environment(\.agentConversationActions, AgentConversationActions(reply: { text in
                window.agentReplyQuote = AgentMessageMarkup.quote(text)
            }, react: reaction))
            .onAppear {
                bridge.agentProvider = .remote
                bridge.acceptsOnlyText = true
            }
            .onChange(of: canSend && retryPrompt == nil, initial: true) { _, enabled in
                bridge.canSubmit = enabled
                bridge.sendHandler = { [weak input = window, send] in
                    guard let window = input else { return }
                    let text = window.inputText
                    if await send(text), window.inputText == text { window.inputText = "" }
                }
                bridge.cancelStreamingHandler = { [stop] in stop() }
            }
            .onChange(of: messages, initial: true) { bridge.messages = messages }
            .onChange(of: pendingSubmission, reconcileDraft)
            .onChange(of: isStreaming, initial: true) { bridge.isStreaming = isStreaming }
            .onChange(of: messages.isEmpty) { if messages.isEmpty { window.agentReplyQuote = nil } }
    }
    #else
    @Environment(\.runtimeAgentChat) private var chat
    @State private var draft = ""
    @State private var replyQuote: String?
    @State private var followingLatest = true

    var body: some View {
        Group {
            if let chat {
                chat(contact, RemoteAgentInput(
                    actions: actions, messages: messages, approval: approval, approvalSource: approvalSource, decide: decide,
                    offline: offline, busy: busy, connectionNotice: connectionNotice, reconnect: reconnect,
                    missingProvider: missingProvider, retry: retryAction,
                    text: $draft, replyQuote: $replyQuote, isStreaming: isStreaming,
                    canSend: canSend && retryPrompt == nil, send: submit, react: reaction, stop: stop
                ))
            } else {
                ChatTranscriptList(items: ChatTranscriptListItem.items(for: messages, agentConversation: true),
                    isStreaming: isStreaming, isAtBottom: $followingLatest) { _ in EmptyView() }
                controls
            }
        }
        .environment(\.isAgentConversation, true)
        .environment(\.showsTranscriptMessageSlider, false)
        .environment(\.agentConversationActions, AgentConversationActions(reply: { text in
            replyQuote = AgentMessageMarkup.quote(text)
        }, react: reaction))
        .sensoryFeedback(.selection, trigger: replyQuote)
        .onChange(of: pendingSubmission, reconcileDraft)
        .onChange(of: messages.isEmpty) { if messages.isEmpty { replyQuote = nil } }
    }

    private var retryAction: (() -> Void)? {
        guard let retryPrompt, canSend else { return nil }
        return {
            Task {
                guard await send(retryPrompt), messageText(draft) == retryPrompt else { return }
                draft = ""
                replyQuote = nil
            }
        }
    }

    private func messageText(_ text: String) -> String {
        replyQuote.map { AgentMessageMarkup.reply(to: $0, text: text) } ?? text
    }

    private func submit(_ text: String) {
        let quote = replyQuote
        let message = messageText(text)
        let original = draft
        Task {
            guard await send(message) else { return }
            if draft == original { draft = "" }
            if replyQuote == quote { replyQuote = nil }
        }
    }
    #endif
}
