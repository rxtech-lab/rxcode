import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func memoryEditsPreserveTheProfileAndRejectConflicts() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(phone.id, setup: UUID())
    var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review", provider: .codex, model: "model")
    agent.petLookId = "cat-buddy"
    _ = try await f.runtime.execute(.saveAgent(agent))
    let save = RuntimeCommand.saveAgentMemory(agent.id, memory: "Keep notes", expected: nil)
    _ = try await f.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    #expect(try await f.send(save, from: phone).error != nil)
    _ = try await f.runtime.execute(.grant(phone.id, [.agents, .projects]))
    agent.memory = "Keep notes"
    #expect(try await f.send(save, from: phone).agents == [agent])
    var draft = agent
    draft.memory = nil
    draft.symbol = "star"
    agent.symbol = draft.symbol
    #expect(try await f.send(.saveAgentProfile(draft, expectedMemory: nil), from: phone).agents == [agent])
    draft.memory = "Conflicting profile edit"
    #expect(try await f.send(.saveAgentProfile(draft, expectedMemory: nil), from: phone).error != nil)
    let stale = RuntimeCommand.saveAgentMemory(agent.id, memory: "Other notes", expected: nil)
    #expect(try await f.send(stale, from: phone).error != nil)
    let oversized = String(repeating: "a", count: 65_000)
    #expect(try await f.send(.saveAgentMemory(agent.id, memory: oversized, expected: agent.memory), from: phone).error != nil)
    let restarted = try Runtime(root: f.root)
    #expect(try await restarted.execute(.agents).agents == [agent])
    let clear = RuntimeCommand.saveAgentMemory(agent.id, memory: nil, expected: agent.memory)
    agent.memory = nil
    #expect(try await restarted.execute(clear).agents == [agent])
    _ = try await restarted.execute(.removeAgent(agent.id))
    await #expect(throws: RuntimeFailure.self) { try await restarted.execute(save) }
    #expect(try await restarted.execute(.agents).agents == [])
}

@Test func assignmentsUseTheHelperAndStaySeparateFromPersonalRuns() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let client = f.root.appendingPathComponent("opencode")
    try """
    #!/bin/sh
    \(Fixture.rpcReply)
    read -r init
    rpc_reply "$init" '{}'
    read -r session
    rpc_reply "$session" '{"sessionId":"assignment"}'
    read -r prompt
    case "$prompt" in *private*) exit 1 ;; *helper-note*Scout*) ;; *) exit 1 ;; esac
    echo '{"method":"session/request_permission","id":7,"params":{"toolCall":{"title":"Review"},"options":[{"kind":"allow_once","optionId":"yes"}]}}'
    read -r reply
    echo '{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Reviewed"}}}}'
    rpc_reply "$prompt" '{"stopReason":"end_turn"}'
    """.write(to: client, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: client.path)
    var owner = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
    owner.memory = "private"
    var helper = RuntimeAgent(id: UUID(), name: "Writer", instructions: "", provider: .opencode, model: nil)
    helper.memory = "helper-note"
    let mac = RuntimeIdentity(), phone = RuntimeIdentity()
    for device in [mac, phone] { _ = try await f.runtime.bootstrap(device.id, setup: UUID()) }
    _ = try await f.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    for agent in [owner, helper] { _ = try await f.runtime.execute(.saveAgent(agent)) }
    let rule = AgentAutomation(agent: helper.id, trigger: .completed, prompt: "Follow up")
    _ = try await f.runtime.execute(.saveAutomation(rule))

    let submission = RuntimeSubmission(agent: helper.id, provider: .opencode, prompt: "Review", delegatedBy: owner.id)
    #expect(try await f.send(.submit(submission), from: phone).error != nil)
    let run = try #require(try await f.send(.submit(submission), from: mac).runs?.first)
    #expect(try await f.send(.submit(submission), from: mac).runs?.first?.id == run.id)
    let pending = try #require(try await f.wait(run.id, for: .waiting).pending)
    let approve = RuntimeCommand.decide(run.id, approval: pending.id, allow: true)
    #expect(try await f.send(.runs, from: phone).runs?.isEmpty == true)
    for command in [RuntimeCommand.fetch(run.id, after: 0), .interrupt(run.id), approve] {
        #expect(try await f.send(command, from: phone).error != nil)
    }
    for id in [owner.id, helper.id] {
        #expect(try await f.send(.removeAgent(id), from: mac).error != nil)
    }
    #expect(try await f.send(approve, from: mac).error == nil)
    let completed = try await f.wait(run.id, for: .completed)
    #expect(completed.agentReadAt == nil)
    #expect(completed.events.contains { $0.text == "Reviewed" })
    #expect(await f.runtime.state.automations?[rule.id]?.events.isEmpty == true)
    let history = try await f.send(.runs, from: mac)
    #expect(history.runs?.first?.submission == submission)

    let personal = RuntimeSubmission(agent: helper.id, parent: run.id, provider: .opencode, prompt: "Continue")
    #expect(try await f.send(.submit(personal), from: mac).error != nil)
    let follow = RuntimeSubmission(agent: helper.id, parent: run.id, provider: .opencode, prompt: "Continue", delegatedBy: owner.id)
    let second = try #require(try await f.send(.submit(follow), from: mac).runs?.first)
    _ = try await f.wait(second.id, for: .waiting)
    #expect(try await f.send(.interrupt(second.id), from: mac).error == nil)
    let restarted = try Runtime(root: f.root)
    let saved = try #require(try await restarted.execute(.fetch(second.id, after: 0)).runs?.first)
    #expect(saved.phase == .interrupted && saved.pending == nil)
    #expect(saved.submission.delegatedBy == owner.id && saved.submission.agent == helper.id)
}

@Test func invalidAssignmentCannotLaunch() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let owner = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
    let helper = RuntimeAgent(id: UUID(), name: "Writer", instructions: "", provider: .opencode, model: nil)
    for agent in [owner, helper] { _ = try await f.runtime.execute(.saveAgent(agent)) }
    let invalid: [RuntimeSubmission] = [
        .init(agent: helper.id, provider: .opencode, prompt: "Review", delegatedBy: helper.id),
        .init(agent: helper.id, provider: .opencode, prompt: "Review", delegatedBy: UUID()),
        .init(agent: UUID(), provider: .opencode, prompt: "Review", delegatedBy: owner.id),
        .init(agent: helper.id, provider: .codex, prompt: "Review", delegatedBy: owner.id),
        .init(agent: helper.id, provider: .opencode, model: "other", prompt: "Review", delegatedBy: owner.id),
        .init(agent: helper.id, provider: .opencode, prompt: " ", delegatedBy: owner.id),
        .init(agent: helper.id, provider: .opencode, prompt: "Review", taskID: UUID(), delegatedBy: owner.id),
        .init(workspace: UUID(), agent: helper.id, provider: .opencode, prompt: "Review", delegatedBy: owner.id),
    ]
    for submission in invalid {
        await #expect(throws: RuntimeFailure.self) { try await f.runtime.execute(.submit(submission)) }
    }
    #expect(await f.runtime.runs.isEmpty)
}
