import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func scheduledAgentAndHookSurviveRestart() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let client = f.root.appendingPathComponent("agy")
    try """
    #!/bin/sh
    test "$1" = acp || exit 1
    \(Fixture.rpcReply)
    read -r init
    rpc_reply "$init" '{}'
    read -r new
    rpc_reply "$new" '{"sessionId":"scheduled"}'
    read -r prompt
    case "$prompt" in *apricot*) ;; *) exit 1 ;; esac
    echo '{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Done"}}}}'
    rpc_reply "$prompt" '{"stopReason":"end_turn"}'
    """.write(to: client, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: client.path)
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .acp("antigravity"), model: nil)
    let phone = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(phone.id, setup: UUID())
    #expect(try await f.send(.saveAgent(agent), from: phone).error == nil)
    let task = AgentAutomation(agent: agent.id, trigger: .once, prompt: "Check")
    let hook = AgentAutomation(agent: agent.id, trigger: .completed, prompt: "Review")
    for rule in [task, hook] {
        #expect(try await f.send(.saveAutomation(rule), from: phone).error == nil)
    }
    // The scheduled run and its hook both need the latest memory, even after a restart.
    #expect(try await f.send(.saveAgentMemory(agent.id, memory: "apricot", expected: nil), from: phone).error == nil)
    try await f.runtime.runAutomations(now: task.nextFire.addingTimeInterval(-1))
    #expect(await f.runtime.runs.isEmpty)
    try await f.runtime.runAutomations()
    let first = try #require(await f.runtime.runs.values.first)
    #expect(first.automationID == task.id)
    let completed = try await f.wait(first.id, for: .completed)
    #expect(completed.agentReadAt == nil)
    let restarted = try Runtime(root: f.root, providerDirectory: f.root)
    try await restarted.runAutomations()
    let follow = try #require(await restarted.runs.values.first { $0.automationID == hook.id })
    #expect(follow.submission.prompt.contains("Done"))
    for _ in 0..<200 {
        if await restarted.runs[follow.id]?.phase.active == false { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(await restarted.runs[follow.id]?.phase == .completed)
    try await restarted.runAutomations()
    #expect(await restarted.runs.count == 2)
    _ = try await restarted.execute(.removeAgent(agent.id))
    #expect(await restarted.state.automations?.isEmpty == true)
}

@Test func automationPermissionsAndCalendar() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(phone.id, setup: UUID())
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
    _ = try await f.runtime.execute(.saveAgent(agent))
    let rule = AgentAutomation(agent: agent.id, trigger: .daily, prompt: "Review",
        nextFire: try Date("2026-03-07T15:00:00Z", strategy: .iso8601), timeZone: "America/New_York")
    var entry = AutomationState(rule: rule, owner: nil)
    entry.advance(after: try Date("2026-03-09T15:00:00Z", strategy: .iso8601))
    #expect(entry.rule.nextFire.ISO8601Format() == "2026-03-10T14:00:00Z")
    #expect(try await f.send(.saveAutomation(rule), from: phone).error == nil)
    _ = try await f.runtime.execute(.grant(phone.id, [.agents, .projects]))
    #expect(try await f.send(.saveAutomation(rule), from: phone).error != nil)
    #expect(await f.runtime.state.automations?[rule.id]?.rule.enabled == false)
    try await f.runtime.runAutomations()
    #expect(await f.runtime.runs.isEmpty)
}
