import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
import ViewInspector
@testable import RxCodeChatKit
#if os(macOS)
import SwiftUI
#endif

@MainActor
struct RuntimePersonalChatTests {
    private func turn() -> RuntimeRun {
        RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Check the build"))
    }

    @Test func voiceCallsShowWhatEachSideSaid() async throws {
        var call = turn()
        call.voiceCall = true
        call.phase = .running
        call.events = [
            .init(id: 1, kind: .status, text: "Connected"),
            .init(id: 2, kind: .status, text: "Is the build green?", fromUser: true),
            .init(id: 3, kind: .tool, text: "swift test", tool: .init(id: "tool", name: "Bash")),
            .init(id: 4, kind: .text, text: "Yes, it passed.")
        ]
        let messages = call.agentMessages
        #expect(messages.map(\.role) == [.user, .assistant])
        #expect(messages.map(\.content) == ["Is the build green?", "Yes, it passed."])
        #expect(Set(messages.map(\.id)).count == 2)
        #expect(messages.map(\.id) == call.agentMessages.map(\.id))

        let root = URL.temporaryDirectory.appending(path: "RuntimeVoiceHistory.\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = RuntimeAgent(id: try #require(call.submission.agent), name: "Scout", instructions: "",
                                 provider: .codex, model: nil)
        call.phase = .completed
        // Save and load share the cache's serial I/O queue.
        let cache = RuntimeAgentHistoryCache(root: root)
        cache.save([call], machine: "host", agent: agent)
        let saved = try #require(await cache.load(machine: "host", agent: agent).first)
        #expect(saved.agentMessages.map(\.content) == messages.map(\.content))
        // Status lines other than speech stay out of the saved copy.
        #expect(saved.events.first?.text.isEmpty == true)
    }

    @Test func liveCallsNeedCodexAndAnUpdatedRuntime() {
        func canCall(_ installed: [RuntimeProvider], _ capabilities: Set<RuntimeCapability>) -> Bool {
            RuntimeStatus(name: "Build", system: "Linux", architecture: "arm64", version: "test",
                cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: installed,
                permissions: Set(RuntimePermission.allCases), lingers: nil, capabilities: capabilities).canCallAgents
        }
        let all = Set(RuntimeCapability.allCases)
        #expect(canCall([.claude, .codex], all))
        #expect(!canCall([.claude], all))
        #expect(!canCall([.codex], all.subtracting([.voiceCalls])))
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
    @MainActor private final class ComposerCapture {
        weak var view: NSView?
        func save(to path: String) throws {
            let host = try #require(view)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path))
        }
    }

    // The AppKit windows exercise the same application input system.
    enum LastTurn: Sendable, CaseIterable {
        case completed, active, failedWithSession, failedWithoutSession, changedModel, changedClient, changedAfterFailure
        case interrupted, legacyInterrupted, legacyFailed, completedWithoutSession
    }

    @Test(.serialized, arguments: [false, true], LastTurn.allCases)
    func composerSendsAFollowUpToTheSelectedAgent(startOffline: Bool, lastTurn: LastTurn) async throws {
        let active = lastTurn == .active
        let startsNew = lastTurn == .legacyInterrupted || lastTurn == .legacyFailed
        let interrupted = lastTurn == .interrupted || lastTurn == .legacyInterrupted
        let suite = "RuntimePersonalChat.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = RuntimeDirectory(defaults: defaults, agentHistory: .init(root: root))
        let host = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .acp("gemini"), model: "pro")
        var features = Set(RuntimeCapability.allCases)
        if startsNew || lastTurn == .changedAfterFailure { features.remove(.agentChatRecovery) }
        let status = RuntimeStatus(name: host.name, system: "Linux", architecture: "arm64", version: "test",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [agent.provider, .claude],
            permissions: Set(RuntimePermission.allCases), lingers: nil, capabilities: features)
        try directory.recordContact(with: host, hostName: host.name)
        directory.updateStatus(status, on: host, route: "Direct")
        directory.updateAgents([agent], on: host)
        let live = try #require(directory.contacts.first)
        let cached = try #require(RuntimeDirectory(defaults: defaults).contacts.first)
        var first = RuntimeRun(submission: .init(agent: agent.id, provider: agent.provider, model: agent.model, prompt: "Hi"))
        first.conversationID = first.id
        let failed = [.failedWithSession, .failedWithoutSession, .legacyFailed, .changedAfterFailure].contains(lastTurn)
        first.phase = active ? .running : interrupted ? .interrupted : failed ? .failed : .completed
        if !active && !interrupted && (!failed || lastTurn == .failedWithSession) && lastTurn != .completedWithoutSession {
            first.session = "chat"
        }
        if first.phase == .failed {
            first.failure = "Docker isn't running, or this Linux user can't use it."
        } else if !active && !interrupted {
            first.events = [.init(id: 1, kind: .text, text: "What should I review?")]
        }
        var sent: [RuntimeSubmission] = []
        let capture = ComposerCapture()
        let environment = ProcessInfo.processInfo.environment
        // Polls can run between the acknowledgement and the cache assertion.
        // Return the same accepted turns as the runtime's journal.
        var history = [first]
        var acknowledged: Bool { history.count > 1 }
        var conversationReady = false
        var view = RuntimeChat(machine: host, agent: agent, workspace: nil, initial: startOffline ? nil : first,
                               agentHeader: { actions in
                                   conversationReady = active ? actions?.activity == .working : actions?.canStart == true
                                   return AnyView(EmptyView())
                               }, directoryContact: startOffline ? cached : nil, request: { command, machine in
            #expect(machine.id == host.id)
            var reply = RuntimeReply()
            switch command {
            case .conversations:
                reply.cursor = RuntimeConversationCursor(epoch: UUID(), revision: 1)
                reply.conversations = RuntimeConversation.group(history)
            case .history(let id, let after, _, _) where id == first.id:
                let start = history.firstIndex { $0.id == after } ?? 0
                reply.runs = Array(history[start...])
            case .submit(let submission):
                sent.append(submission)
                if lastTurn == .completed, !startOffline, let path = environment["RXCODE_AGENT_SEND_CAPTURE"] {
                    try await Task.sleep(for: .milliseconds(750))
                    let host = try #require(capture.view)
                    #expect(editor(in: host)?.string.isEmpty == true)
                    try capture.save(to: path)
                }
                var accepted = RuntimeRun(submission: submission)
                accepted.conversationID = submission.parent == nil ? accepted.id : first.conversationID
                reply.runs = [accepted]
                history.append(accepted)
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
        }
        // History may take more than one run loop to load after a reconnect.
        // Wait for this turn to reach the header before sending the follow-up.
        let readyBy = ContinuousClock.now + .seconds(5)
        while !conversationReady, ContinuousClock.now < readyBy {
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(conversationReady)
        var selected = agent
        if lastTurn == .changedModel || lastTurn == .changedClient || lastTurn == .changedAfterFailure {
            selected.provider = lastTurn == .changedClient ? .claude : agent.provider
            selected.model = lastTurn == .changedClient ? "sonnet" : nil
            directory.updateAgents([selected], on: host, changedID: agent.id)
            let updated = try #require(directory.contacts.first)
            let edited = RuntimeChat(machine: host, agent: selected, workspace: nil, initial: view.initial,
                                     agentHeader: view.agentHeader, directoryContact: startOffline ? updated : nil,
                                     request: view.request, directory: directory)
            controller.rootView = edited.frame(width: 850, height: 600)
            try await Task.sleep(for: .milliseconds(180))
            if lastTurn == .changedClient, startOffline, let path = environment["RXCODE_AGENT_MODEL_CAPTURE"] {
                capture.view = controller.view
                try capture.save(to: path)
            }
        }
        #expect(editor(in: controller.view)?.string == "Review @main")
        let ready = try #require(editor(in: controller.view))
        capture.view = controller.view
        if lastTurn == .interrupted, !startOffline, let path = environment["RXCODE_AGENT_RECOVERY_CAPTURE"] {
            try capture.save(to: path)
        }
        ready.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let deadline = ContinuousClock.now + .seconds(2)
        // Return resets the input method and replaces the underlying NSTextView.
        while !acknowledged || editor(in: controller.view)?.string.isEmpty != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(acknowledged)
        #expect(editor(in: controller.view)?.string == "")
        #expect(sent.count == 1)
        let message = try #require(sent.first)
        #expect(message.prompt == "Review @main")
        #expect(message.agent == agent.id)
        #expect(message.provider == selected.provider)
        #expect(message.model == selected.model)
        #expect(message.parent == (startsNew ? nil : first.id))
        #expect(message.conversationID == (startsNew ? nil : first.conversationID))
        #expect(message.permissionMode == nil)
        if startOffline {
            let saved = await directory.agentHistory.load(machine: host.id, agent: selected)
            #expect(saved.count == (startsNew ? 1 : 2))
            #expect(saved.last?.submission.id == message.id)
            #expect(saved.last?.agentMessages.first?.agentHasRead == false)
        }
    }
    #endif

    @Test func outgoingTextUsesTheSameBubbleBeforeAndAfterDelivery() throws {
        let run = turn()
        let sentAt = Date.now
        let sending = RuntimeRun.agentTranscript([], pending: run.submission, sendingAt: sentAt)
        let pending = try #require(sending.first)
        #expect(pending.timestamp == sentAt)
        #expect(pending.isSendingToAgent)
        #expect(pending.agentHasRead == nil)
        let bubble = AgentConversationBubble(message: pending, layout: AgentBubbleLayout())
        #expect(try bubble.inspect().find(text: "Sending…").string() == "Sending…")
        let restored = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(pending))
        #expect(!restored.isSendingToAgent)

        // A poll may deliver the same message while the submit request is still in flight.
        let accepted = RuntimeRun.agentTranscript([run], pending: run.submission, sendingAt: sentAt)
        #expect(accepted.count == 1)
        let delivered = try #require(accepted.first)
        #expect(!delivered.isSendingToAgent)
        #expect(delivered.agentHasRead == false)
        #expect(delivered.blocks == pending.blocks)
        let before = ChatTranscriptListItem.items(for: sending, agentConversation: true)
        let after = ChatTranscriptListItem.items(for: accepted, agentConversation: true)
        #expect(before.map(\.id) == after.map(\.id))
        #expect(RuntimeRun.agentTranscript([], pending: run.submission, sendingAt: nil).isEmpty)
    }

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

    @Test func personalChatKeepsJSONUIInputAndOutcomeButHidesOtherTools() throws {
        var run = turn()
        let json = #"{"spec":{"root":"b","elements":{"b":{"type":"Button","props":{"label":"Go","action":{"type":"send_message","text":"Continue"}}}}}}"#
        run.events = [
            .init(id: 1, kind: .tool, text: "shell", tool: .init(id: "a", name: "shell")),
            .init(id: 2, kind: .tool, text: "card", tool: .init(id: "b", name: "show_ui", inputJSON: json)),
            .init(id: 3, kind: .tool, text: "card", tool: .init(id: "b", name: "show_ui", output: "Done", failed: false))
        ]
        let tools = run.agentMessages.flatMap(\.toolCalls)
        #expect(tools.count == 1)
        let card = try #require(tools.first)
        #expect(card.result == "Done")
        #expect(JSONUITool.payload(from: card.input).spec?.issues == [])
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
