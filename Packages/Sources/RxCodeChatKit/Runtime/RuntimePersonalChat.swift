import RuntimeProtocol
import RxCodeCore
import SwiftUI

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
        let prompt = ChatMessage(id: submission.id, role: .user,
            blocks: [.text(submission.prompt, id: submission.id.uuidString)], timestamp: created)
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
    let retryPrompt: String?
    let approval: RuntimeApproval?
    let decide: ((Bool) -> Void)?
    let offline: Bool
    let busy: Bool
    let connectionNotice: String?
    let reconnect: (() -> Void)?
    let missingProvider: String?
    let send: (String) async -> Bool
    let stop: () -> Void
    @ViewBuilder var accessory: () -> Accessory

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
            }, react: nil))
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
                    actions: actions, messages: messages, approval: approval, decide: decide,
                    offline: offline, busy: busy, connectionNotice: connectionNotice, reconnect: reconnect,
                    missingProvider: missingProvider, retry: retryAction,
                    text: $draft, replyQuote: $replyQuote, isStreaming: isStreaming,
                    canSend: canSend && retryPrompt == nil, send: submit, stop: stop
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
        }, react: nil))
        .sensoryFeedback(.selection, trigger: replyQuote)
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
