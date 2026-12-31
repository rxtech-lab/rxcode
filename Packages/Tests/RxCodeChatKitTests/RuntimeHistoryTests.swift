import Foundation
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeHistoryTests {
    @Test(arguments: [true, false])
    func modelEditReopensLatestPersonalConversationInsteadOfAnOlderMatchingModel(paged: Bool) async throws {
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: "new")
        var old = RuntimeRun(submission: .init(agent: agent.id, provider: .codex, model: "new", prompt: "Earlier"))
        old.conversationID = UUID()
        var latest = RuntimeRun(submission: .init(agent: agent.id, provider: .codex, model: "old", prompt: "Current"))
        let conversationID = UUID()
        latest.conversationID = conversationID
        latest.session = "resume-this"
        latest.phase = .completed
        latest.events = [.init(id: 1, kind: .text, text: "Public answer")]
        let request: RuntimeHistory.Request = { command in
            var reply = RuntimeReply()
            switch command {
            case .runs: reply.runs = [old, latest]
            case .conversations:
                reply.cursor = .init(epoch: UUID(), revision: 1)
                reply.conversations = RuntimeConversation.group([old, latest])
            case .history(conversationID, nil, 0, _), .fetch(latest.id, 0): reply.runs = [latest]
            default: throw RuntimeFailure("Wrong conversation")
            }
            return reply
        }
        let snapshot = try await RuntimeHistory().refreshed(paged: paged, request: request)
        let history = try await snapshot.personalHistory(for: agent, cached: [old], paged: paged, request: request)
        #expect(history.map(\.id) == [latest.id])
        #expect(history.first?.agentMessages == latest.agentMessages)
        #expect(history.first?.session == latest.session)
    }

    @Test func cachedConversationResumesFromTheFirstActiveRunAndRefreshesApprovals() async throws {
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
        let id = UUID()
        var first = RuntimeRun(submission: .init(agent: agent.id, provider: .codex, prompt: "Build"))
        first.conversationID = id
        first.phase = .running
        first.events = [.init(id: 1, kind: .text, text: "Checking")]
        var queued = RuntimeRun(submission: .init(agent: agent.id, parent: first.id, provider: .codex,
                                                 prompt: "Test", conversationID: id))
        queued.conversationID = id
        let snapshot = try await RuntimeHistory().refreshed(paged: true) { _ in
            var reply = RuntimeReply()
            reply.cursor = .init(epoch: UUID(), revision: 1)
            reply.conversations = [.init(id: id, turns: [first, queued])]
            return reply
        }
        let read = Date()
        let result = try await snapshot.personalHistory(for: agent, cached: [first, queued], paged: true) { command in
            guard case .history(id, first.id, 1, _) = command else { throw RuntimeFailure("Wrong cursor") }
            var update = first
            update.events = []
            update.phase = .waiting
            update.agentReadAt = read
            update.pending = .init(detail: "Approve?", expires: .distantFuture)
            var reply = RuntimeReply()
            reply.runs = [update, queued]
            return reply
        }
        #expect(result.map(\.id) == [first.id, queued.id])
        #expect(result.first?.events.map(\.text) == ["Checking"])
        #expect(result.first?.pending?.detail == "Approve?")
        #expect(result.first?.agentReadAt == read)
        #expect(result.last?.agentMessages.first?.agentHasRead == false)
    }

    @Test func replacementConversationDoesNotInheritCachedBubblesOrSession() async throws {
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
        var cached = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "Old"))
        cached.conversationID = UUID()
        var failed = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "New"))
        failed.conversationID = UUID()
        failed.phase = .failed
        let snapshot = try await RuntimeHistory().refreshed(paged: true) { _ in
            var reply = RuntimeReply()
            reply.cursor = .init(epoch: UUID(), revision: 1)
            reply.conversations = RuntimeConversation.group([failed])
            return reply
        }
        let result = try await snapshot.personalHistory(for: agent, cached: [cached], paged: true) { command in
            guard case .history(let reference, nil, 0, _) = command, reference == failed.conversationID
            else { throw RuntimeFailure("Stale conversation") }
            var reply = RuntimeReply()
            reply.runs = [failed]
            return reply
        }
        #expect(result.map(\.id) == [failed.id])
        #expect(result.first?.agentMessages.first?.agentHasRead == false)
    }

    @Test func invalidCachedCursorRestartsFromTheHostJournal() async throws {
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
        var latest = RuntimeRun(submission: .init(agent: agent.id, provider: .codex, prompt: "Check"))
        latest.conversationID = UUID()
        latest.session = "live"
        latest.phase = .completed
        var cached = latest
        cached.session = nil
        cached.events = [.init(id: 9, kind: .text, text: "Stale response")]
        let snapshot = try await RuntimeHistory().refreshed(paged: true) { _ in
            var reply = RuntimeReply()
            reply.cursor = .init(epoch: UUID(), revision: 1)
            reply.conversations = RuntimeConversation.group([latest])
            return reply
        }
        var offsets: [Int] = []
        let result = try await snapshot.personalHistory(for: agent, cached: [cached], paged: true) { command in
            guard case .history(_, _, let offset, _) = command else { throw RuntimeFailure("Unexpected command") }
            offsets.append(offset)
            if offset != 0 { throw RuntimeFailure("Invalid history cursor") }
            var reply = RuntimeReply()
            reply.runs = [latest]
            return reply
        }
        #expect(offsets == [9, 0])
        #expect(result.last?.session == "live")
        #expect(result.last?.events.isEmpty == true)
    }

    private func cursor(_ epoch: UUID, _ revision: Int) throws -> RuntimeConversationCursor {
        let json = #"{"epoch":"\#(epoch)","revision":\#(revision)}"#
        return try JSONDecoder().decode(RuntimeConversationCursor.self, from: Data(json.utf8))
    }

    @Test func pagesRetainIdentityAndResetOnPermissionChange() async throws {
        let workspace = UUID()
        let first = RuntimeRun(submission: .init(workspace: workspace, provider: .codex, prompt: "First"))
        let second = RuntimeRun(submission: .init(workspace: workspace, provider: .codex, prompt: "Second"))
        let follow = RuntimeRun(submission: .init(workspace: workspace, parent: first.id, provider: .codex,
                                                  prompt: "Next"))
        let id = UUID(), epoch = UUID()
        let cursor1 = try cursor(epoch, 1), cursor2 = try cursor(epoch, 2), cursor3 = try cursor(epoch, 3)
        let other = try cursor(UUID(), 1)
        var snapshot = try await RuntimeHistory().refreshed(paged: true) { command in
            guard case .conversations(let after, _) = command else { throw RuntimeFailure("Wrong transport") }
            var reply = RuntimeReply()
            if after == nil {
                reply.conversations = [.init(id: id, turns: [first])]
                reply.cursor = cursor1
                reply.more = true
            } else {
                #expect(after == cursor1)
                reply.conversations = [.init(id: second.id, turns: [second])]
                reply.cursor = cursor2
            }
            return reply
        }
        #expect(snapshot.summaries.count == 2)
        snapshot.accepted(follow)
        #expect(snapshot.summaries.first?.title == "First")
        #expect(snapshot.summaries.first?.id == id)
        snapshot = try await snapshot.refreshed(paged: true) { command in
            guard case .conversations(let after, _) = command else { throw RuntimeFailure("Wrong transport") }
            #expect(after == cursor2)
            var reply = RuntimeReply()
            reply.conversations = [.init(id: id, turns: [first, follow])]
            reply.cursor = cursor3
            return reply
        }
        #expect(snapshot.summaries.count == 2)
        #expect(snapshot.summaries.first(where: { $0.id == id })?.runIDs == [first.id, follow.id])
        snapshot = try await snapshot.refreshed(paged: true) { _ in
            var reply = RuntimeReply()
            reply.conversations = []
            reply.cursor = other
            return reply
        }
        #expect(snapshot.summaries.isEmpty && snapshot.runs.isEmpty)
    }

    @Test func agentPagesKeepHostIdentityAcrossAnOptimisticAssignmentReply() async throws {
        let owner = UUID(), helper = UUID(), conversation = UUID()
        let start = RuntimeRun(submission: .init(agent: helper, provider: .claude, prompt: "Review", delegatedBy: owner))
        let follow = RuntimeRun(submission: .init(agent: helper, parent: start.id, provider: .claude,
                                                  prompt: "Continue", delegatedBy: owner, conversationID: conversation))
        let next = RuntimeConversationCursor(epoch: UUID(), revision: 1)
        var snapshot = try await RuntimeHistory().refreshed(paged: true) { _ in
            var reply = RuntimeReply()
            reply.conversations = [.init(id: conversation, turns: [start])]
            reply.cursor = next
            return reply
        }
        snapshot.accepted(follow)
        snapshot.accepted(follow)
        let assignments = AgentPage.subagents.conversations(for: owner, in: snapshot.summaries)
        #expect(assignments.map(\.id) == [conversation])
        #expect(assignments.first?.runIDs == [start.id, follow.id])
        #expect(assignments.first?.latest.id == follow.id)
        #expect(assignments.first?.title == "Review")
        #expect(AgentPage.history.conversations(for: helper, in: snapshot.summaries).isEmpty)
        #expect(AgentPage.subagents.conversations(for: UUID(), in: snapshot.summaries).isEmpty)
    }

    @Test func observingALiveTurnFollowsAnotherDevicesReplyWithoutReplayingText() async throws {
        let project = UUID(), conversation = UUID()
        var initial = RuntimeRun(submission: .init(workspace: project, provider: .codex, prompt: "Phone"))
        initial.conversationID = conversation
        initial.events = [.init(id: 1, kind: .text, text: "A")]
        initial.phase = .running
        var follow = RuntimeRun(submission: .init(workspace: project, parent: initial.id, provider: .codex, prompt: "Mac"))
        follow.conversationID = conversation
        follow.phase = .waiting
        follow.pending = .init(detail: "Approve", expires: .now.addingTimeInterval(90))
        let result = try await RuntimeHistory.history(for: conversation, updating: [initial], paged: true) { command in
            guard case .history(let id, let after, let seen, _) = command,
                  id == conversation, after == initial.id, seen == 1 else { throw RuntimeFailure("Wrong cursor") }
            var reply = RuntimeReply()
            var finished = initial
            finished.phase = .completed
            finished.events = [.init(id: 2, kind: .text, text: "B")]
            reply.runs = [finished, follow]
            return reply
        }
        #expect(result.first?.events.map(\.text) == ["A", "B"])
        #expect(result.last?.pending == follow.pending)
    }

    @Test func legacySessionBeyondFiftyTurnsLoadsOnceAndStaysOnItsRoot() async throws {
        let project = UUID()
        var runs: [RuntimeRun] = []
        for index in 0...55 {
            var turn = RuntimeRun(submission: .init(workspace: project, parent: runs.last?.id, provider: .codex, prompt: "Turn \(index)"))
            turn.phase = .completed
            runs.append(turn)
        }
        var count = 0
        let request: RuntimeHistory.Request = { command in
            var reply = RuntimeReply()
            switch command {
            case .runs: reply.runs = runs
            case .fetch(let id, _):
                count += 1
                reply.runs = runs.filter { $0.id == id }
            default: throw RuntimeFailure("Legacy host")
            }
            return reply
        }
        let loaded = try await RuntimeHistory.history(for: runs[22].id, updating: [], paged: false, request: request)
        let again = try await RuntimeHistory.history(for: runs[0].id, updating: loaded, paged: false, request: request)
        #expect(again.map(\.id) == runs.map(\.id))
        #expect(again.last?.conversationID == runs[0].id)
        #expect(count == 56)
    }

    @Test func onlyRuntimeDecisionsGetApprovalStyling() throws {
        var run = RuntimeRun(submission: .init(workspace: UUID(), provider: .codex, prompt: "Review"))
        run.events = [
            .init(id: 1, kind: .text, text: "Allowed once"),
            .init(id: 2, kind: .decision, text: "Allowed once"),
            .init(id: 3, kind: .decision, text: "Denied"),
            .init(id: 4, kind: .decision, text: "Timed out"),
        ]
        let transcript = run.projectTranscript
        let blocks = try #require(transcript.messages.last?.blocks)
        #expect(blocks.compactMap(\.text) == run.events.map(\.text))
        #expect(transcript.decisionIDs == Set(blocks.dropFirst().map(\.id)))
        #expect(transcript.messages == run.projectMessages)
    }

    @Test func projectToolUpdatesHaveOneOutcomeAndStayOutOfPersonalText() throws {
        var run = RuntimeRun(submission: .init(workspace: UUID(), provider: .codex, prompt: "Test"))
        run.phase = .completed
        run.events = [
            .init(id: 1, kind: .tool, text: "Shell", tool: .init(id: "a", name: "Shell", inputJSON: #"{"command":"test"}"#)),
            .init(id: 2, kind: .tool, text: "Shell", tool: .init(id: "a", name: "Shell", output: "failed", failed: true)),
            .init(id: 3, kind: .tool, text: "Legacy")
        ]
        let message = try #require(run.projectMessages.last)
        let tools = message.blocks.compactMap(\.toolCall)
        #expect(tools.count == 2)
        #expect(tools.first?.input["command"]?.stringValue == "test")
        #expect(tools.first?.result == "failed" && tools.first?.isError == true)
        #expect(tools.last?.result?.contains("unavailable") == true)
        #expect(run.agentMessages.count == 1)
    }
}
