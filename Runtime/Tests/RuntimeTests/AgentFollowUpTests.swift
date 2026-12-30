import Foundation
import RuntimeProtocol
import RxCodeRuntimeCore
import Testing

@testable import RuntimeHost

@Test(arguments: ["sameClient", "newClient", "switchBack", "otherAccount", "failedSwitch"])
func personalModelSwitchPreservesHistoryAndResumesOnlyTheChosenClient(_ change: String) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: "sonnet")
    let id = UUID()
    _ = try f.client("claude", """
        read -r prompt
        printf '%s' "$*" > arguments
        printf '%s' "$prompt" > message
        echo '{"type":"system","subtype":"init","session_id":"claude-session"}'
        echo '{"type":"result","is_error":false,"session_id":"claude-session"}'
        """)
    _ = try await f.runtime.execute(.saveAgent(agent))
    var turns: [RuntimeRun] = []
    if change == "switchBack" || change == "otherAccount" {
        var earlier = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "Earlier message"))
        earlier.conversationID = id
        earlier.phase = .completed
        earlier.session = "earlier-session"
        if change == "otherAccount" { earlier.account = UUID() }
        try await f.runtime.persist(earlier)
        turns.append(earlier)
    }
    let same = change == "sameClient"
    var previous = RuntimeRun(submission: .init(agent: agent.id, parent: turns.last?.id,
        provider: same ? .claude : .codex, model: "old", prompt: "Original question", conversationID: id))
    previous.conversationID = id
    previous.phase = .completed
    previous.session = "previous-session"
    if !same { previous.account = UUID() }
    previous.add(.text, "Original answer")
    previous.add(.tool, "Private tool details")
    try await f.runtime.persist(previous)
    turns.append(previous)
    if change == "failedSwitch" {
        var failed = RuntimeRun(submission: .init(agent: agent.id, parent: previous.id, provider: .claude,
            model: agent.model, prompt: "Undelivered message", conversationID: id))
        failed.conversationID = id
        failed.phase = .failed
        try await f.runtime.persist(failed)
        turns.append(failed)
    }

    let follow = RuntimeSubmission(agent: agent.id, parent: turns.last?.id, provider: .claude, model: agent.model,
                                   prompt: "Follow up", conversationID: id)
    let accepted = try #require(try await f.runtime.execute(.submit(follow)).runs?.first)
    let completed = try await f.wait(accepted.id, for: .completed)
    #expect(completed.account == nil)
    #expect(completed.submission == follow)
    #expect(completed.conversationID == id)
    #expect(completed.session == "claude-session")
    let folder = f.root.appendingPathComponent("agents/\(agent.id)")
    let arguments = try String(contentsOf: folder.appendingPathComponent("arguments"), encoding: .utf8)
    let prompt = try String(contentsOf: folder.appendingPathComponent("message"), encoding: .utf8)
    #expect(arguments.contains("--model sonnet"))
    #expect(arguments.contains("--resume previous-session") == same)
    #expect(arguments.contains("--resume earlier-session") == (change == "switchBack"))
    #expect(arguments.contains("--resume ") == (same || change == "switchBack"))
    #expect(prompt.contains("Original question") == !same)
    #expect(prompt.contains("Original answer") == !same)
    #expect(!prompt.contains("Private tool details"))
    #expect(!prompt.contains("Undelivered message"))
    #expect(!prompt.contains("previous-session"))
    #expect(prompt.contains("Follow up"))
    if change == "switchBack" { #expect(!prompt.contains("Earlier message")) }

    try ConversationState.append([completed], to: &turns)
    let restarted = try Runtime(root: f.root, providerDirectory: f.root)
    let history = try await restarted.execute(.history(id, after: nil, event: 0, limit: 16))
    #expect(history.runs?.map(\.id) == turns.map(\.id))
    #expect(history.runs?.last?.submission.prompt == "Follow up")
}

@Test func changingClientsRequiresAnExplicitPersonalConversation() throws {
    let id = UUID(), agent = UUID()
    var previous = RuntimeRun(submission: .init(agent: agent, provider: .codex, prompt: "First"))
    previous.conversationID = id
    previous.session = "private"
    previous.phase = .completed
    func change(_ conversation: UUID?, owner: UUID? = nil, workspace: UUID? = nil, delegate: UUID? = nil) -> RuntimeSubmission {
        .init(workspace: workspace, agent: owner ?? agent, parent: previous.id, provider: .claude,
              prompt: "Second", delegatedBy: delegate, conversationID: conversation)
    }
    for invalid in [change(nil), change(UUID()), change(id, owner: UUID()), change(id, workspace: UUID()),
                    change(id, delegate: UUID())] {
        #expect(throws: RuntimeFailure.self) { try ConversationState.validate(invalid, after: previous) }
    }
    previous.automationID = UUID()
    #expect(throws: RuntimeFailure.self) { try ConversationState.validate(change(id), after: previous) }
}

@Test(arguments: ["completed", "failed", "interrupted", "revoked", "profile", "cancelQueued"])
func personalFollowUpsWaitForTheSessionAndKeepDeliveryOrder(_ outcome: String) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    _ = try fixture.client("claude", """
        read -r prompt
        case "$*" in
            *"--resume saved"*)
                case "$prompt" in
                    *second*) echo second >> starts ;;
                    *third*) echo third >> starts ;;
                    *) exit 9 ;;
                esac
                ;;
            *)
                test ! -e starts || exit 8
                echo first > starts
                echo '{"type":"system","subtype":"init","session_id":"saved"}'
                echo '{"type":"control_request","request_id":"approval","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"check"}}}'
                read -r decision
                ;;
        esac
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Reply"}]}}'
        echo '{"type":"result","is_error":\(outcome == "failed"),"session_id":"saved"}'
        """)
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    _ = try await fixture.runtime.execute(.account(.claude, .add("Work")))
    let initial = RuntimeSubmission(agent: agent.id, provider: .claude, prompt: "first")
    let first = try #require(try await fixture.runtime.execute(.submit(initial)).runs?.first)
    let conversation = try #require(first.conversationID)
    let waiting = try await fixture.wait(first.id, for: .waiting)
    let approval = try #require(waiting.pending)
    let account = try #require(waiting.account)
    _ = try await fixture.runtime.execute(.account(.claude, .select(nil)))
    for id in [nil, UUID()] {
        let wrong = RuntimeSubmission(agent: agent.id, parent: first.id, provider: .claude,
                                      prompt: "wrong", conversationID: id)
        #expect(try await fixture.send(.submit(wrong), from: phone).error != nil)
    }
    let follow = RuntimeSubmission(agent: agent.id, parent: first.id, provider: .claude,
                                   prompt: "second", conversationID: conversation)
    let second = try #require(try await fixture.send(.submit(follow), from: phone).runs?.first)
    #expect(try await fixture.send(.submit(follow), from: phone).runs?.first?.id == second.id)
    let race = RuntimeSubmission(agent: agent.id, parent: first.id, provider: .claude,
                                 prompt: "stale", conversationID: conversation)
    #expect(try await fixture.send(.submit(race), from: phone).error != nil)
    let tail = RuntimeSubmission(agent: agent.id, parent: second.id, provider: .claude,
                                 prompt: "third", conversationID: conversation)
    let third = try #require(try await fixture.send(.submit(tail), from: phone).runs?.first)
    for pending in [second, third] {
        #expect(pending.phase == .accepted && pending.session == nil)
        #expect(pending.account == account && pending.agentReadAt == nil)
        #expect(pending.events.isEmpty)
    }
    let before = try await fixture.runtime.execute(.history(conversation, after: nil, event: 0, limit: 10))
    #expect(before.runs?.first?.pending == approval)
    #expect(before.runs?.map(\.id) == [first.id, second.id, third.id])
    let next = try await fixture.runtime.execute(.history(conversation, after: first.id, event: waiting.events.count, limit: 1))
    #expect(next.runs?.first?.id == second.id)
    switch outcome {
    case "revoked":
        _ = try await fixture.runtime.execute(.revoke(phone.id))
    case "profile":
        let changed = RuntimeAgent(id: agent.id, name: agent.name, instructions: "", provider: .claude, model: "other")
        _ = try await fixture.runtime.execute(.saveAgent(changed))
    case "cancelQueued":
        _ = try await fixture.runtime.execute(.interrupt(second.id))
    default: break
    }
    if outcome == "interrupted" {
        _ = try await fixture.runtime.execute(.interrupt(first.id))
    } else {
        _ = try await fixture.runtime.execute(.decide(first.id, approval: approval.id, allow: true))
        _ = try await fixture.wait(first.id, for: outcome == "failed" ? .failed : .completed)
    }
    let completed = outcome == "completed"
    let last = try await fixture.wait(third.id, for: completed ? .completed : .failed)
    #expect((last.agentReadAt != nil) == completed)
    let after = try await fixture.runtime.execute(.history(conversation, after: nil, event: 0, limit: 10))
    let middle = try #require(after.runs?.first(where: { $0.id == second.id }))
    #expect(middle.phase == (completed ? .completed : outcome == "cancelQueued" ? .interrupted : .failed))
    #expect((middle.agentReadAt != nil) == completed)
    #expect(after.runs?.map(\.id) == [first.id, second.id, third.id])
    #expect(await fixture.runtime.followUps.isEmpty)
    let starts = fixture.root.appendingPathComponent("agents/\(agent.id)/starts")
    #expect(try String(contentsOf: starts, encoding: .utf8) == (completed ? "first\nsecond\nthird\n" : "first\n"))
    let restarted = try Runtime(root: fixture.root, providerDirectory: fixture.root)
    let retry = try #require(try await restarted.execute(.submit(tail)).runs?.first)
    #expect(retry.id == third.id && retry.agentReadAt == last.agentReadAt)
}
