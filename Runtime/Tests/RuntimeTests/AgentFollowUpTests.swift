import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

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
