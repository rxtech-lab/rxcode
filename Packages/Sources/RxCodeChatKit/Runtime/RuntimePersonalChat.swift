import RuntimeProtocol
import RxAgentManagement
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
    public let liveBrowserRunID: UUID?
    public let canStart: Bool
    public let canCall: Bool
    public let call: () -> Void
    public let newConversation: () -> Void
    public let history: () -> Void
    public let subagents: (() -> Void)?
    public let memory: (() -> Void)?
    public let schedules: (() -> Void)?
    public let hooks: (() -> Void)?
    /// The page that shows below the header, on hosts that keep the chat and its pages in one place.
    public let selection: AgentCapacity
    public let show: (AgentCapacity) -> Void
    let makePage: @MainActor (AgentPage) -> RuntimeAgentPage?

    /// Hosts with their own navigation stack can push a page using the chat's runtime connection.
    @MainActor public func destination(_ feature: AgentCapacity) -> (some View)? {
        AgentPage(feature).flatMap { makePage($0) }
    }
}

private extension RuntimeSubmission {
    nonisolated func agentPrompt(at timestamp: Date) -> ChatMessage {
        ChatMessage(id: id, role: .user, blocks: [.text(prompt, id: id.uuidString)], timestamp: timestamp)
    }
}

extension RuntimeRun {
    /// Show an outgoing bubble during the request, never in persisted history.
    /// A poll can deliver the same turn before the submit request returns.
    nonisolated static func agentTranscript(
        _ timeline: [RuntimeRun], pending: RuntimeSubmission?, sendingAt: Date?, files: [UUID: URL] = [:]
    ) -> [ChatMessage] {
        var messages = timeline.flatMap { $0.chatMessages(files: files) }
        if let sendingAt, let pending, !timeline.contains(where: { $0.submission.id == pending.id }) {
            var message = pending.agentPrompt(at: sendingAt)
            message.isSendingToAgent = true
            messages.append(message)
        }
        return messages
    }

    /// Only the submitted message and the client's public text belong in a
    /// personal chat. Tool names, decisions and lifecycle events stay in history.
    nonisolated var agentMessages: [ChatMessage] { chatMessages(files: [:]) }

    private nonisolated func chatMessages(files: [UUID: URL]) -> [ChatMessage] {
        if isVoiceCall { return callMessages }
        var prompt = submission.agentPrompt(at: created)
        if isPersonalAgentMessage {
            // The host acknowledged delivery. Older hosts have no read clock,
            // but provider output or an approval still proves the prompt was read.
            prompt.agentHasRead = agentReadAt != nil || phase == .completed || phase == .waiting
                || pending != nil || events.contains {
                    $0.kind == .text || $0.tool != nil || $0.kind == .decision
                }
            prompt.agentReadAt = agentReadAt
        }
        let prompts = isAssignmentReport == true ? [] : [prompt]
        var blocks: [MessageBlock] = []
        var cards: [String: ToolCall] = [:]
        var text = ""
        var separated = false
        // The reply's first text keeps the ID it had before cards could split it.
        func flushText(_ event: Int) {
            guard !text.isEmpty else { return }
            let isFirst = !blocks.contains { $0.isText }
            blocks.append(.text(text, id: isFirst ? id.uuidString : "\(id.uuidString)/\(event)"))
            text = ""
        }
        for event in events {
            if let delivery = event.delivery, let kind = AgentMessagingTool.Kind(rawValue: delivery.tool) {
                flushText(event.id)
                let key = "\(id.uuidString)/delivery/\(event.id)"
                var call = ToolCall(id: key, name: delivery.tool, input: delivery.arguments.mapValues(JSONValue.string))
                let attachments = delivery.files.compactMap { file -> AgentSentFile? in
                    guard let url = files[file.id] else { return nil }
                    return AgentSentFile(kind: kind == .image ? "image" : "file", name: file.name, file: url.path)
                }
                if attachments.count != delivery.files.count {
                    call = ToolCall(id: key, name: AgentMessagingTool.Kind.text.rawValue, input: ["text": .string(event.text)])
                }
                call.result = AgentSentFile.combined(attachments)?.encoded() ?? "Sent."
                blocks.append(.toolCall(call))
            } else if event.kind == .text {
                if separated && !text.isEmpty { text += "\n\n" }
                text += event.text
                separated = false
            } else if event.kind == .tool {
                separated = true
                guard let tool = event.tool else { continue }
                // Only cards that need the user belong here, like a terminal.
                let previous = cards[tool.id]
                var call = previous ?? ToolCall(id: "\(id.uuidString)/\(event.id)", name: tool.name)
                if let json = tool.inputJSON,
                   let input = try? JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8)) {
                    call.input = input
                }
                if let failed = tool.failed {
                    call.isError = failed
                    call.result = tool.output
                }
                guard previous != nil || AgentTerminalTool.card(for: call) != nil || JSONUITool.matches(call) else { continue }
                cards[tool.id] = call
                if let index = blocks.firstIndex(where: { $0.toolCall?.id == call.id }) {
                    blocks[index] = .toolCall(call)
                } else {
                    flushText(event.id)
                    blocks.append(.toolCall(call))
                }
            }
        }
        // Project accepted deliveries per turn. A later voice call or older
        // client in this same conversation can still supply public text.
        if events.contains(where: { $0.delivery != nil }) {
            flushText(events.count + 1)
            var message = ChatMessage(id: id, role: .assistant, blocks: blocks,
                isResponseComplete: !phase.active, timestamp: created)
            message = AgentConversationProjection.visibleMessage(message)
            if phase == .failed {
                message.isError = true
                message.blocks.append(.text(failure ?? String(localized: "The agent couldn’t complete this request.", bundle: .module),
                                            id: id.uuidString + "/failure"))
            }
            return prompts + [message]
        }
        if phase == .failed {
            if !text.isEmpty { text += "\n\n" }
            text += failure ?? String(localized: "The agent couldn’t complete this request.", bundle: .module)
        }
        flushText(events.count + 1)
        guard !blocks.isEmpty else { return prompts }
        // The runtime has already selected visible deltas. Keep the streaming
        // state on the bridge so the local private-reasoning filter leaves them visible.
        let reply = ChatMessage(id: id, role: .assistant, blocks: blocks,
            isResponseComplete: !phase.active, timestamp: created, isError: phase == .failed)
        return prompts + [reply]
    }

    /// A call shows what each side said, without its placeholder prompt.
    private nonisolated var callMessages: [ChatMessage] {
        func key(_ event: Int) -> UUID {
            var bytes = id.uuid
            withUnsafeMutableBytes(of: &bytes) { buffer in
                for offset in 0..<4 { buffer[15 - offset] ^= UInt8(truncatingIfNeeded: event >> (offset * 8)) }
            }
            return UUID(uuid: bytes)
        }
        var messages = spoken.map { line in
            let id = key(line.id)
            var message = ChatMessage(id: id, role: line.fromUser == true ? .user : .assistant,
                blocks: [.text(line.text, id: id.uuidString)], isResponseComplete: true, timestamp: created)
            if line.fromUser == true { message.agentHasRead = true }
            return message
        }
        if phase == .failed {
            let text = failure ?? String(localized: "The agent couldn’t complete this request.", bundle: .module)
            messages.append(ChatMessage(id: id, role: .assistant, blocks: [.text(text, id: id.uuidString)],
                isResponseComplete: true, timestamp: created, isError: true))
        }
        return messages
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
    public let promptDeletions: RuntimePromptDeletions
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
    public let draftConversationID: UUID?
    public let draftReady: Bool
    public let submitDraft: (String) async -> Bool
    @MainActor public func send(_ text: String) { Task { _ = await submitDraft(text) } }
    public let react: ((AgentTapback?, String, UUID?) -> Void)?
    public let stop: () -> Void
}

extension EnvironmentValues {
    /// Only local copies verified by this runtime conversation may bypass paired Mac transfers.
    @Entry public var runtimeAgentFiles: Set<String> = []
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
    let directory: RuntimeDirectory
    let actions: RemoteAgentChatActions
    let draftConversationID: UUID?
    let draftReady: Bool
    let messages: [ChatMessage]
    let isStreaming: Bool
    let canSend: Bool
    let needsFreshChat: Bool
    let pendingSubmission: RuntimeSubmission?
    let cardSubmissionID: UUID?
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
        guard current == nil, let previous, previous.id != cardSubmissionID,
              messages.contains(where: { $0.id == previous.id && $0.role == .user && !$0.isSendingToAgent })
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
        guard canSend, !needsFreshChat, retryPrompt == nil else { return nil }
        return { tapback, text, ownMessageID in
            let message = AgentMessageMarkup.tapback(tapback, on: text, ownMessageID: ownMessageID)
            Task { _ = await send(message) }
        }
    }

    #if os(macOS)
    @ViewBuilder
    private var controls: some View {
        accessory()
        if let retryPrompt, canSend {
            HStack {
                Text("Delivery unconfirmed.").font(.callout).foregroundStyle(.secondary)
                Button("Retry Message", systemImage: "arrow.clockwise") {
                    Task {
                        guard await send(retryPrompt) else { return }
                        if pendingSubmission?.id != cardSubmissionID, window.inputText == retryPrompt { window.inputText = "" }
                    }
                }
            }
            .padding(8)
        }
    }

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
            .onChange(of: canSend && retryPrompt == nil ? contact.agent : nil, initial: true) { _, profile in
                // A profile edit can replace the send closure while the composer stays enabled.
                bridge.canSubmit = profile != nil
                bridge.sendHandler = { [weak input = window, send] in
                    guard let window = input else { return }
                    let text = window.inputText
                    window.inputText = ""
                    if !(await send(text)), window.inputText.isEmpty { window.inputText = text }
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

    // The app supplies the only mobile conversation UI. This bridge owns
    // delivery and draft reconciliation, never a second transcript.
    var body: some View {
        chat?(contact, RemoteAgentInput(
            actions: actions, messages: messages,
            promptDeletions: .init(directory: directory, machineID: contact.machine.id),
            approval: approval, approvalSource: approvalSource, decide: decide,
            offline: offline, busy: busy, connectionNotice: connectionNotice, reconnect: reconnect,
            missingProvider: missingProvider, retry: retryAction,
            text: $draft, replyQuote: $replyQuote, isStreaming: isStreaming,
            canSend: canSend && retryPrompt == nil, draftConversationID: draftConversationID,
            draftReady: draftReady, submitDraft: submit, react: reaction, stop: stop
        ))
        .onChange(of: pendingSubmission, reconcileDraft)
        .onChange(of: messages.isEmpty) { if messages.isEmpty { replyQuote = nil } }
    }

    private var retryAction: (() -> Void)? {
        guard let retryPrompt, canSend else { return nil }
        return {
            Task {
                guard await send(retryPrompt), pendingSubmission?.id != cardSubmissionID, messageText(draft) == retryPrompt else { return }
                draft = ""
                replyQuote = nil
            }
        }
    }

    private func messageText(_ text: String) -> String {
        replyQuote.map { AgentMessageMarkup.reply(to: $0, text: text) } ?? text
    }

    private func submit(_ text: String) async -> Bool {
        let quote = replyQuote
        let message = messageText(text)
        let original = draft
        draft = ""
        replyQuote = nil
        if await send(message) { return true }
        if draft.isEmpty, replyQuote == nil {
            draft = original
            replyQuote = quote
        }
        return false
    }
    #endif
}
