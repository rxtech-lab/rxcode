import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit
#if os(macOS)
import SwiftUI
#endif

@MainActor
struct RuntimePersonalChatTests {
    private func turn() -> RuntimeRun {
        RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Check the build"))
    }

    @Test func helperApprovalsStayWithTheOwnerAndResolveOnTheOriginalRun() throws {
        let owner = UUID()
        func scope(_ permissions: Set<RuntimePermission>) -> RuntimeChatApproval.Scope? {
            let status = RuntimeStatus(name: "Build", system: "Linux", architecture: "arm64", version: "test",
                cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 1, pending: 1, installed: [.codex],
                permissions: permissions, lingers: nil, capabilities: Set(RuntimeCapability.allCases))
            return .init(machine: "host", owner: owner, status: status)
        }
        let permissions: Set<RuntimePermission> = [.agents, .projects, .execute, .approve]
        for permission in permissions {
            #expect(scope(permissions.subtracting([permission])) == nil)
        }
        let authorized = try #require(scope(permissions))
        let now = Date()
        var helper = RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Review", delegatedBy: owner))
        helper.phase = .waiting
        helper.pending = RuntimeApproval(detail: "Run tests?", expires: now.addingTimeInterval(60))
        var unrelated = RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Edit", delegatedBy: UUID()))
        unrelated.phase = .waiting
        unrelated.pending = RuntimeApproval(detail: "Write?", expires: now.addingTimeInterval(120))
        let summaries = RuntimeConversation.group([unrelated, helper])
        let approval = try #require(RuntimeChatApproval.next(in: summaries, scope: authorized, now: now))
        #expect(approval.source?.contains("Review") == true)
        guard case .decide(let id, let prompt, let allow) = approval.decision(allow: false) else {
            Issue.record("Expected a decision for the helper")
            return
        }
        #expect(id == helper.id)
        #expect(prompt == helper.pending?.id)
        #expect(!allow)
        #expect(RuntimeChatApproval.next(in: summaries, scope: authorized, now: now.addingTimeInterval(60)) == nil)
        helper.phase = .completed
        #expect(RuntimeChatApproval.next(in: RuntimeConversation.group([helper]), scope: authorized, now: now) == nil)
    }

    #if os(macOS)
    @Test(arguments: [false, true], [false, true])
    func composerSendsAFollowUpToTheSelectedAgent(startOffline: Bool, active: Bool) async throws {
        let suite = "RuntimePersonalChat.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = RuntimeDirectory(defaults: defaults, agentHistory: .init(root: root))
        let host = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .acp("gemini"), model: "pro")
        let status = RuntimeStatus(name: host.name, system: "Linux", architecture: "arm64", version: "test",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [agent.provider],
            permissions: Set(RuntimePermission.allCases), lingers: nil, capabilities: Set(RuntimeCapability.allCases))
        try directory.recordContact(with: host, hostName: host.name)
        directory.updateStatus(status, on: host, route: "Direct")
        directory.updateAgents([agent], on: host)
        let live = try #require(directory.contacts.first)
        let cached = try #require(RuntimeDirectory(defaults: defaults).contacts.first)
        var first = RuntimeRun(submission: .init(agent: agent.id, provider: agent.provider, model: agent.model, prompt: "Hi"))
        first.conversationID = first.id
        first.phase = active ? .running : .completed
        first.session = active ? nil : "chat"
        var sent: [RuntimeSubmission] = []
        var view = RuntimeChat(machine: host, agent: agent, workspace: nil, initial: startOffline ? nil : first,
                               directoryContact: startOffline ? cached : nil, request: { command, machine in
            #expect(machine.id == host.id)
            var reply = RuntimeReply()
            switch command {
            case .conversations:
                reply.cursor = RuntimeConversationCursor(epoch: UUID(), revision: 1)
                reply.conversations = RuntimeConversation.group([first])
            case .history(let id, _, _, _) where id == first.id:
                reply.runs = [first]
            case .submit(let submission):
                sent.append(submission)
                var accepted = RuntimeRun(submission: submission)
                accepted.conversationID = first.conversationID
                reply.runs = [accepted]
            default: throw RuntimeFailure("Unexpected request")
            }
            return reply
        }, directory: directory)
        let controller = NSHostingController(rootView: view.frame(width: 850, height: 600))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderBack(nil)
        defer { window.close() }
        func editor(in view: NSView) -> NSTextView? {
            if let field = view as? NSTextView, field.isEditable { return field }
            for child in view.subviews {
                if let field = editor(in: child) { return field }
            }
            return nil
        }
        try await Task.sleep(for: .milliseconds(450))
        let field = try #require(editor(in: controller.view))
        field.insertText("Review @main", replacementRange: field.selectedRange())
        try await Task.sleep(for: .milliseconds(150))
        if startOffline {
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await Task.sleep(for: .milliseconds(100))
            #expect(sent.isEmpty)
            view.directoryContact = live
            controller.rootView = view.frame(width: 850, height: 600)
            try await Task.sleep(for: .milliseconds(400))
            #expect(editor(in: controller.view)?.string == "Review @main")
        }
        let ready = try #require(editor(in: controller.view))
        ready.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let deadline = ContinuousClock.now + .seconds(2)
        // Return resets the input method and replaces the underlying NSTextView.
        while editor(in: controller.view)?.string.isEmpty != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(editor(in: controller.view)?.string == "")
        #expect(sent.count == 1)
        let message = try #require(sent.first)
        #expect(message.prompt == "Review @main")
        #expect(message.agent == agent.id)
        #expect(message.provider == agent.provider)
        #expect(message.model == agent.model)
        #expect(message.parent == first.id)
        #expect(message.conversationID == first.conversationID)
        #expect(message.permissionMode == nil)
        if startOffline {
            let saved = await directory.agentHistory.load(machine: host.id, agent: agent)
            #expect(saved.last?.submission.id == message.id)
            #expect(saved.last?.agentMessages.first?.agentHasRead == false)
        }
    }
    #endif

    @Test func receiptsFollowProviderAcceptanceAndUseTheSharedBubbleLayout() throws {
        var first = turn()
        first.phase = .running
        first.session = "created"
        first.events = [.init(id: 1, kind: .tool, text: "Download Docker image")]
        #expect(first.agentMessages.first?.agentHasRead == false)
        first.phase = .failed
        #expect(first.agentMessages.first?.agentHasRead == false)
        let read = Date(timeIntervalSince1970: 1_800_000_000)
        first.agentReadAt = read
        #expect(first.agentMessages.first?.agentReadAt == read)
        #expect(first.agentMessages.first?.agentHasRead == true)
        #expect(first.agentMessages.last?.agentHasRead == nil)
        var follow = RuntimeRun(submission: .init(agent: first.submission.agent, parent: first.id,
                                                  provider: .codex, prompt: "Check again"))
        func receipts() -> [UUID] {
            ChatTranscriptListItem.items(for: first.agentMessages + follow.agentMessages,
                                         agentConversation: true).compactMap { row in
                guard case .message(let message) = row.kind, message.agentHasRead != nil,
                      row.agentLayout?.showsReceipt == true else { return nil }
                return message.id
            }
        }
        #expect(receipts() == [first.submission.id, follow.submission.id])
        follow.phase = .waiting
        #expect(receipts() == [follow.submission.id])
        #expect(follow.agentMessages.first?.agentReadAt == nil)
        follow.automationID = UUID()
        #expect(follow.agentMessages.first?.agentHasRead == nil)
        #expect(first.projectMessages.first?.agentHasRead == nil)
    }

    @Test func chatKeepsStableBubblesWhileStreamingPublicText() {
        var run = turn()
        run.phase = .running
        run.events = [.init(id: 1, kind: .status, text: "userMessage")]
        #expect(run.agentMessages.map(\.content) == ["Check the build"])
        run.events.append(.init(id: 2, kind: .text, text: "The **build"))
        let partial = run.agentMessages
        #expect(partial.first?.agentHasRead == true)
        #expect(partial.first?.agentReadAt == nil)
        #expect(partial.map(\.role) == [.user, .assistant])
        #expect(AgentConversationProjection.visibleMessages(partial).last?.content == "The **build")
        #expect(partial.last?.isResponseComplete == false)

        run.events += [
            .init(id: 3, kind: .text, text: "** passed."),
            .init(id: 4, kind: .tool, text: "shell"),
            .init(id: 5, kind: .decision, text: "allowed"),
            .init(id: 6, kind: .changes, text: "build.log"),
            .init(id: 7, kind: .text, text: "Tests passed."),
            .init(id: 8, kind: .status, text: "completed"),
        ]
        run.phase = .completed
        let messages = run.agentMessages
        #expect(messages.map(\.content) == ["Check the build", "The **build** passed.\n\nTests passed."])
        #expect(messages.map(\.id) == partial.map(\.id))
        #expect(messages.flatMap(\.blocks).map(\.id) == partial.flatMap(\.blocks).map(\.id))
        #expect(messages.last?.isResponseComplete == true)
        let rows = ChatTranscriptListItem.items(for: messages, agentConversation: true)
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.agentLayout != nil })
    }

    @Test func failedTurnShowsTheRuntimeReasonAndKeepsPartialOutput() {
        var run = turn()
        run.phase = .failed
        run.failure = "Client unavailable"
        #expect(run.agentMessages.last?.isError == true)
        #expect(run.agentMessages.last?.content == "Client unavailable")
        run.events = [.init(id: 1, kind: .text, text: "Checking…")]
        #expect(run.agentMessages.last?.content == "Checking…\n\nClient unavailable")
    }

    @Test func activityTracksTheTurnAndPendingApproval() {
        var run = turn()
        #expect(run.agentActivity == .working)
        run.phase = .running
        #expect(run.agentActivity == .working)
        run.pending = .init(detail: "Run tests?", expires: .distantFuture)
        #expect(run.agentActivity == .waiting)
        run.pending = nil
        run.phase = .waiting
        #expect(run.agentActivity == .waiting)
        run.phase = .completed
        #expect(run.agentActivity == .idle)
        run.phase = .interrupted
        #expect(run.agentActivity == .idle)
        run.phase = .failed
        #expect(run.agentActivity == .failed)
    }
}
