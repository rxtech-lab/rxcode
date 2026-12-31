import RuntimeProtocol
import RxAgentManagement
import RxCodeCore
import RxCodeSync
@testable import RxCodeMobile
import ViewInspector
@testable import RxCodeChatKit
import SwiftUI
import XCTest

extension RuntimeVisualTests {
    func testAgent() async throws {
        let suite = "RuntimeAgentChat.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RuntimeAgentHistoryCache(root: root)
        let directory = RuntimeDirectory(defaults: defaults, agentHistory: cache)
        let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Home Server")
        try directory.recordContact(with: machine, hostName: machine.name)
        directory.updateStatus(agentHost, on: machine, route: "Direct")
        var agent = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "Review changes.", provider: .codex, model: nil)
        agent.petLookId = MobilePetPreset.cat.rawValue
        let intro = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil, directory: directory)
        let idleWidth = try await captureAgent("Remote agent introduction", chat: intro)
        var turn = RuntimeRun(submission: .init(agent: agent.id, provider: .codex, prompt: "What should I check before merging?"))
        turn.phase = .running
        // Provider acceptance can arrive before any reply, without changing the phase.
        let readAt = Date()
        for read in [false, true] {
            turn.agentReadAt = read ? readAt : nil
            let snapshot = MobileChatTranscriptSnapshot(
                agentConversation: true, sessionID: turn.id.uuidString, messages: turn.agentMessages,
                isLoadingPrevious: false, showsEndLoading: false, isStreaming: true, isThinking: false,
                shouldScrollToBottom: false, scrollToBottomAnimated: true, hasMorePrevious: false,
                tailSpacer: MobileTranscriptLayout.agentTail
            )
            XCTAssertFalse(snapshot.showsTyping)
            let row = try XCTUnwrap(snapshot.items.first(where: \.isUserMessage))
            guard case .message(let prompt) = row.kind else { return XCTFail("Missing user bubble") }
            XCTAssertEqual(prompt.id, turn.submission.id)
            XCTAssertEqual(row.agentLayout?.showsReceipt, true)
            XCTAssertEqual(prompt.agentHasRead, read)
            XCTAssertEqual(prompt.agentReadAt, turn.agentReadAt)
            let working = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: turn, request: { [turn] _, _ in
                var reply = RuntimeReply()
                reply.runs = [turn]
                return reply
            }, directory: directory)
            let width = try await captureAgent(read ? "Remote agent read" : "Remote agent delivered",
                                               chat: working, messageCount: 1)
            // A project Stop button beside the agent composer would shrink the field.
            XCTAssertEqual(width, idleWidth, accuracy: 1)
        }
        turn.phase = .completed
        turn.session = "fixture"
        let events: [RuntimeRun.Event] = [
            .init(id: 1, kind: .status, text: "userMessage"),
            .init(id: 2, kind: .text, text: "Try the **model picker**. "),
            .init(id: 3, kind: .text, text: "Switch clients, save the agent, then reopen it to check the selection."),
            .init(id: 4, kind: .status, text: "completed")
        ]
        directory.updateAgents([agent], on: machine)
        let contact = try XCTUnwrap(directory.contacts.first)
        turn.conversationID = turn.id
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil,
                               directoryContact: contact, request: { command, _ in
            var reply = RuntimeReply()
            if case .conversations = command {
                reply.conversations = RuntimeConversation.group([turn])
                reply.cursor = .init(epoch: UUID(), revision: 1)
                return reply
            }
            guard case .history(let id, _, let offset, _) = command, id == turn.id else {
                throw RuntimeFailure("Unexpected command")
            }
            var update = turn
            update.events = Array(events.dropFirst(offset))
            reply.runs = [update]
            return reply
        }, directory: directory)
        let completedWidth = try await captureAgent("Personal agent", chat: chat, messageCount: 2)
        XCTAssertEqual(completedWidth, idleWidth, accuracy: 1)
        let saved = await cache.load(machine: machine.id, agent: agent)
        XCTAssertEqual(saved.first?.agentReadAt, readAt)
        XCTAssertNil(saved.first?.session)
        let reopened = RuntimeDirectory(defaults: defaults, agentHistory: .init(root: root))
        let offline = try XCTUnwrap(reopened.contacts.first)
        XCTAssertFalse(offline.canChat)
        let restored = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil,
                                   directoryContact: offline, request: { _, _ in
            XCTFail("An offline contact must not request history or send messages")
            throw URLError(.notConnectedToInternet)
        }, directory: reopened)
        let cachedWidth = try await captureAgent("Remote agent cached history", chat: restored, messageCount: 2)
        XCTAssertEqual(cachedWidth, idleWidth, accuracy: 1)
    }

    func testRemoteAgentModelChangeKeepsPreviousMessages() async throws {
        let original = reviewer(on: agentHost)
        let suite = "RuntimeAgentModel.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = URL.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let directory = RuntimeDirectory(defaults: defaults, agentHistory: .init(root: root))
        let machine = original.machine
        try directory.recordContact(with: machine, hostName: machine.name)
        directory.updateStatus(agentHost, on: machine, route: "Encrypted relay")
        var agent = original.agent
        var first = RuntimeRun(submission: .init(agent: agent.id, provider: agent.provider,
                                                model: agent.model, prompt: "Which tests should I run?"))
        first.conversationID = UUID()
        first.session = "codex-thread"
        first.phase = .completed
        first.events = [.init(id: 1, kind: .text, text: "Start with the chat history tests, then check the composer on iPhone.")]
        agent.provider = .claude
        agent.model = "sonnet"
        directory.updateAgents([agent], on: machine)
        let updated = try XCTUnwrap(directory.contacts.first)
        var sent: RuntimeSubmission?
        let chat = RuntimeChat(machine: machine, agent: agent, workspace: nil, initial: nil,
                               directoryContact: updated, request: { command, _ in
            var reply = RuntimeReply()
            switch command {
            case .conversations:
                reply.conversations = RuntimeConversation.group([first])
                reply.cursor = .init(epoch: UUID(), revision: 1)
            case .history: reply.runs = [first]
            case .submit(let message):
                sent = message
                var next = RuntimeRun(submission: message)
                next.conversationID = message.conversationID
                next.session = "claude-session"
                next.phase = .completed
                next.events = [.init(id: 1, kind: .text, text: "I’ll check that the messages and draft stay visible.")]
                reply.runs = [next]
            default: throw RuntimeFailure("Unexpected command")
            }
            return reply
        }, directory: directory)
        let preview = chat.remoteAgentChat { contact, input in
            MobileAgentConversationView(source: .runtime(.init(contact: contact, input: input)))
                .onChange(of: input.canSend, initial: true) { _, ready in
                    if ready, sent == nil {
                        XCTAssertEqual(input.messages, first.agentMessages)
                        input.send("Check the composer first.")
                    }
                }
        }
        _ = try await captureAgent("Remote agent after model change", chat: preview, messageCount: 4)
        let follow = try XCTUnwrap(sent)
        XCTAssertEqual(follow.parent, first.id)
        XCTAssertEqual(follow.conversationID, first.conversationID)
        XCTAssertEqual(follow.provider, .claude)
        XCTAssertEqual(follow.model, "sonnet")
    }

    func testAgentCanSendAfterFailedLaunch() async throws {
        try await verifyChatRecovery(after: .failed)
    }

    func testAgentCanSendAfterInterruption() async throws {
        try await verifyChatRecovery(after: .interrupted)
    }

    private func verifyChatRecovery(after phase: RuntimeRun.Phase) async throws {
        let contact = reviewer(on: agentHost)
        let suite = "RuntimeAgentRecovery.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        directory.updateStatus(agentHost, on: contact.machine, route: "Encrypted relay")
        var previous = RuntimeRun(submission: .init(agent: contact.agent.id, provider: contact.agent.provider,
                                                   model: contact.agent.model, prompt: "Check the build"))
        previous.conversationID = UUID()
        previous.phase = phase
        if phase == .failed { previous.failure = "Docker isn't running, or this Linux user can't use it." }
        let chat = RuntimeChat(machine: contact.machine, agent: contact.agent, workspace: nil, initial: previous,
                               request: { [previous] command, _ in
            guard case .history = command else { throw RuntimeFailure("Unexpected request before sending") }
            var reply = RuntimeReply()
            reply.runs = [previous]
            return reply
        }, directory: directory)
        var ready = false
        let preview = chat.remoteAgentChat { contact, input in
            MobileAgentConversationView(source: .runtime(.init(contact: contact, input: input)))
                .onChange(of: input.canSend, initial: true) { _, canSend in
                    ready = canSend
                    if canSend {
                        XCTAssertNil(input.composerNotice)
                        XCTAssertEqual(input.messages, previous.agentMessages)
                        input.text.wrappedValue = "Check the build again"
                    }
                }
        }
        _ = try await captureAgent("Remote agent recovery - \(phase.rawValue)", chat: preview,
                                   messageCount: previous.agentMessages.count)
        XCTAssertTrue(ready)
    }
}
