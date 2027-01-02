import AgentMemory
import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

private extension Runtime {
    func processInfo(_ id: UUID) -> (auto: Bool, prompt: String, instructions: String)? {
        guard let process = processes[id] else { return nil }
        return (process.permissionMode == .auto, process.prompt, process.instructions)
    }
}

private func invoke(_ runtime: Runtime, _ run: UUID, _ tool: String, _ arguments: [String: String] = [:],
                    fails: Bool = false) async throws -> String {
    let bridge = try #require(await runtime.memoryBridges[run])
    let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                  "params": ["name": tool, "arguments": arguments]]
    let bytes = try JSONSerialization.data(withJSONObject: request)
    let response = try #require(await bridge.respond(to: bytes))
    let payload = try JSONDecoder().decode(JSONValue.self, from: response)
    let result = try #require(payload["result"])
    let text = try #require(result["content"]?[0]?["text"]?.stringValue)
    #expect(result["isError"] == .bool(fails), "Unexpected result: \(text)")
    return text
}

private func chat(_ f: Fixture, _ device: RuntimeIdentity, mode: RuntimePermissionMode = .ask) async throws -> RuntimeRun {
    _ = try f.client("claude", "exec sleep 30")
    _ = try await f.runtime.bootstrap(device.id, setup: UUID())
    let agent = try await f.agent(.claude)
    var message = RuntimeSubmission(agent: agent.id, provider: .claude, prompt: "Review the app", permissionMode: mode)
    message.agentTools = true
    return try #require(try await f.send(.submit(message), from: device).runs?.first)
}

@Test func whatsAppEventUsesAdapterWithoutAgentToolBridges() async throws {
    let f = try Fixture(terminalAdapter: #"""
        #!/usr/bin/env python3
        import json, sys
        assert sys.argv[1:] == ["mcp-http"]
        request = json.load(sys.stdin)
        assert request["headers"]["X-WhatsApp-Host"] == "fixture"
        assert request["reportStatus"]
        operation = request["url"].split("/")[-1]
        assert request["method"] == {"tools": "PUT", "events": "GET"}.get(operation, "POST")
        responses = {
            "tools": {"ok": True},
            "events": {"events": [{"id": "12345678-1234-1234-1234-123456789abc", "version": 1}]},
            "claim": {"event": {"text": "Hello"}},
            "progress": {"state": "processing"},
        }
        print(json.dumps({"status": 200, "session": "", "stream": False}))
        print(json.dumps(responses[operation]))
        """#)
    defer { f.cleanup() }
    let agent = try await f.agent(.claude)
    _ = try f.client("claude", "exec sleep 30")
    let registration = f.root.appendingPathComponent("whatsapp.json")
    try JSONEncoder().encode(WhatsAppHost(agent: agent.id, key: "fixture")).write(to: registration)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: registration.path)
    await f.runtime.pollWhatsApp()
    #expect(await f.runtime.reportedWhatsAppTools?.agent == agent.id)
    let run = try #require(try await f.runtime.execute(.runs).runs?.first)
    #expect(run.phase.active)
    #expect(await f.runtime.memoryBridges[run.id] == nil)
    #expect(await f.runtime.terminalBridges[run.id] == nil)
    _ = try await f.runtime.execute(.interrupt(run.id))
}

@Test func chatToolsPersistOnlyDeliveredMessagesAndTransferSnapshots() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    let run = try await chat(f, device)
    let home = f.root.appendingPathComponent("agents/").appendingPathComponent(try #require(run.submission.agent).uuidString)
    let file = home.appendingPathComponent("test.txt")
    try Data("proof".utf8).write(to: file)
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("alias"), withDestinationURL: file)
    await f.runtime.receive(.textDelta("private"), for: run.id)
    _ = try await invoke(f.runtime, run.id, "ide__agent_send_text", ["text": "Ready", "reply_to": "Review the app"])
    _ = try await invoke(f.runtime, run.id, "ide__agent_tapback", ["reaction": "like", "message": "Review the app"])
    for path in ["../config.json", "alias", "/etc/passwd"] {
        _ = try await invoke(f.runtime, run.id, "ide__agent_send_attachment", ["path": path], fails: true)
    }
    _ = try await invoke(f.runtime, run.id, "ide__agent_send_attachment", ["path": "test.txt"])
    try Data("other".utf8).write(to: file)
    try await f.runtime.finish(run.id, phase: .completed)
    let done = try #require(try await f.send(.fetch(run.id, after: 0), from: device).runs?.first)
    #expect(done.events.filter { $0.kind == .text }.map(\.text) == ["Ready", "", "test.txt"])
    let sent = try #require(done.events.compactMap(\.delivery).last?.files.first)
    let read = RuntimeCommand.agentAttachment(run: run.id, file: sent.id, offset: 0, count: 5)
    #expect(try await f.send(read, from: device).data == Data("proof".utf8))
    _ = try await f.runtime.execute(.grant(device.id, [.projects]))
    #expect(try await f.send(read, from: device).error != nil)
}

@Test(arguments: [false, true])
func chatToolsDispatchAndReturnToOriginalConversation(rich: Bool) async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    _ = try f.client("codex", "exec sleep 30")
    _ = try await f.runtime.bootstrap(device.id, setup: UUID())
    let agent = try await f.agent(.codex)
    var request = RuntimeSubmission(agent: agent.id, provider: .codex, prompt: "Review the app")
    if rich { request.agentTools = true }
    let parent = try #require(try await f.send(.submit(request), from: device).runs?.first)
    let project = UUID()
    try FileManager.default.createDirectory(at: f.root.appendingPathComponent("workspaces/demo"), withIntermediateDirectories: true)
    _ = try await f.runtime.execute(.link(id: project, folder: "demo"))
    let projects = try await invoke(f.runtime, parent.id, "ide__get_projects")
    #expect(projects.contains("demo"))
    let result = try await invoke(f.runtime, parent.id, "ide__agent_spawn_subagent",
                                  ["project_id": project.uuidString, "prompt": "Review"])
    let response = try JSONDecoder().decode([String: String].self, from: Data(result.utf8))
    let job = try #require(response["job_id"].flatMap(UUID.init(uuidString:)))
    let worker = try #require(await f.runtime.state.assignments?[job]?.active)
    let turn = try #require(await f.runtime.runs[worker])
    #expect(turn.submission.workspace == project)
    #expect(await f.runtime.processInfo(worker)?.auto == true)
    // An ordinary phone can discover the linked project but cannot inspect or
    // continue the assignment that another device launched in it.
    let phone = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(phone.id, setup: UUID())
    _ = try await f.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    let other = try #require(try await f.send(.submit(.init(agent: agent.id, provider: .codex,
        prompt: "Find projects")), from: phone).runs?.first)
    let linked = try await invoke(f.runtime, other.id, "ide__get_projects")
    let listed = try await invoke(f.runtime, other.id, "ide__get_threads")
    #expect(linked.contains("demo"))
    let threadID = try #require(turn.conversationID)
    #expect(!listed.contains(threadID.uuidString))
    try await f.runtime.finish(other.id, phase: .completed)
    #expect(turn.assignmentOwner == parent.submission.agent && turn.submission.agent == nil)
    let workerTools = try #require(await f.runtime.memoryBridges[worker]?.tools.map(\.name))
    #expect(Set(workerTools) == Set(AgentChatTools.worker.map(\.name)))
    _ = try await invoke(f.runtime, worker, "ide__assignment_check_later", ["action": "schedule", "reason": "Build",
        "at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(120))])
    _ = try await invoke(f.runtime, worker, "ide__assignment_check_later", ["action": "cancel"])
    await f.runtime.receive(.textDelta("Review complete"), for: worker)
    try await f.runtime.finish(worker, phase: .completed)
    try await f.runtime.finish(parent.id, phase: .completed)
    try await f.runtime.processAssignments()
    let report = try #require(await f.runtime.runs.values.first { $0.isAssignmentReport == true })
    #expect(report.conversationID == parent.conversationID && report.usesChatTools == rich)
    #expect(!report.submission.prompt.contains("Review complete"))
    #expect(await f.runtime.processInfo(report.id)?.prompt.contains("Review complete") == true)
    await f.runtime.receive(.textDelta("Result"), for: report.id)
    let visibleText = await f.runtime.runs[report.id]?.events.filter { $0.kind == .text }.map(\.text)
    #expect(visibleText == (rich ? [] : ["Result"]))
    _ = try await f.runtime.execute(.grant(device.id, [.projects, .execute]))
    let denial = try await invoke(f.runtime, report.id, "ide__agent_spawn_subagent",
                                  ["project_id": project.uuidString, "prompt": "Blocked"], fails: true)
    #expect(denial.contains("Manage agents, skills and MCP"))
    try await f.runtime.finish(report.id, phase: .interrupted)
}

@Test(arguments: [false, true])
func chatToolsHonorPhoneAccessOnEveryTurn(rich: Bool) async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    _ = try f.client("codex", "exec sleep 30")
    _ = try await f.runtime.bootstrap(device.id, setup: UUID())
    let agent = try await f.agent(.codex)
    _ = try await f.runtime.execute(.grant(device.id, RuntimePermission.invited))
    var first = RuntimeSubmission(agent: agent.id, provider: .codex, prompt: "Review this project")
    if rich { first.agentTools = true }
    var run = try #require(try await f.send(.submit(first), from: device).runs?.first)
    let bridge = try #require(await f.runtime.memoryBridges[run.id])
    let list = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
    let data = try #require(await bridge.respond(to: list))
    let result = try JSONDecoder().decode(JSONValue.self, from: data)
    let names = try #require(result["result"]?["tools"]?.arrayValue).compactMap { $0["name"]?.stringValue }
    #expect(names.contains("ide__get_projects") && names.contains("ide__get_threads"))
    #expect(!names.contains("ide__agent_spawn_subagent") && !names.contains("ide__agent_jobs"))
    #expect(names.contains("ide__agent_tapback") == rich)
    #expect(names.contains("ide__agent_send_attachment") == rich)
    #expect(await f.runtime.processInfo(run.id)?.instructions.contains("Manage agents, skills and MCP") == true)
    _ = try await invoke(f.runtime, run.id, "ide__agent_send_text", ["text": "Update"])
    run = try #require(await f.runtime.runs[run.id])
    #expect(run.events.filter { $0.kind == .text }.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) == "Update")
    run.session = "existing"
    try await f.runtime.persist(run)
    try await f.runtime.finish(run.id, phase: .completed)
    _ = try await f.runtime.execute(.grant(device.id, RuntimePermission.invited.union([.agents]).subtracting([.approve])))
    let next = RuntimeSubmission(agent: agent.id, parent: run.id, provider: .codex, prompt: "Try again")
    let resumed = try #require(try await f.send(.submit(next), from: device).runs?.first)
    #expect(await f.runtime.memoryBridges[resumed.id]?.tools.contains { $0.name == "ide__agent_spawn_subagent" } == true)
    #expect(await f.runtime.processInfo(resumed.id)?.auto == false)
    try await f.runtime.finish(resumed.id, phase: .interrupted)
}

@Test(arguments: [false, true])
func chatToolsQueueAndResumeExistingProjectThreads(askOnThread: Bool) async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    let parent = try await chat(f, device, mode: askOnThread ? .auto : .ask)
    let project = UUID()
    try FileManager.default.createDirectory(at: f.root.appendingPathComponent("workspaces/demo"), withIntermediateDirectories: true)
    _ = try await f.runtime.execute(.link(id: project, folder: "demo"))
    var original = try #require(try await f.send(.submit(.init(workspace: project, provider: .claude,
        model: "project-model", prompt: "Original", permissionMode: askOnThread ? .ask : .auto)), from: device).runs?.first)
    original.session = "existing"
    try await f.runtime.persist(original)
    let thread = try #require(original.conversationID)
    let input = ["thread_id": thread.uuidString, "prompt": "Continue"]
    let first = try await invoke(f.runtime, parent.id, "ide__agent_spawn_subagent", input)
    let id = try #require(try JSONDecoder().decode([String: String].self, from: Data(first.utf8))["job_id"])
    _ = try await invoke(f.runtime, parent.id, "ide__agent_jobs", ["action": "cancel", "job_id": id])
    let stillRunning = await f.runtime.runs[original.id]?.phase.active
    #expect(stillRunning == true)
    _ = try await invoke(f.runtime, parent.id, "ide__agent_spawn_subagent", input)
    try await f.runtime.finish(original.id, phase: .completed)
    try await f.runtime.processAssignments()
    let worker = try #require(await f.runtime.runs.values.first { $0.assignmentID != nil })
    #expect(worker.submission.parent == original.id && worker.submission.model == "project-model")
    #expect(worker.conversationID == thread && worker.submission.permissionMode == .ask)
    #expect(await f.runtime.processInfo(worker.id)?.auto == false)
    _ = try await invoke(f.runtime, worker.id, "ide__assignment_report", ["kind": "update", "message": "Started"])
    _ = try await f.runtime.execute(.grant(device.id, [.projects, .execute]))
    #expect(await f.runtime.runs[worker.id]?.phase == .interrupted)
    #expect(try await f.send(.fetch(worker.id, after: 0), from: device).error != nil)
    try await f.runtime.finish(parent.id, phase: .interrupted)
}
