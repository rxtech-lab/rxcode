import AgentMemory
import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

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

private func chat(_ f: Fixture, _ device: RuntimeIdentity) async throws -> RuntimeRun {
    _ = try f.client("claude", "exec sleep 30")
    _ = try await f.runtime.bootstrap(device.id, setup: UUID())
    let agent = try await f.agent(.claude)
    var message = RuntimeSubmission(agent: agent.id, provider: .claude, prompt: "Review the app", permissionMode: .ask)
    message.agentTools = true
    return try #require(try await f.send(.submit(message), from: device).runs?.first)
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

@Test func chatToolsDispatchAndReturnToOriginalConversation() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    let parent = try await chat(f, device)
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
    #expect(turn.submission.workspace == project && turn.submission.permissionMode == .ask)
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
    #expect(report.conversationID == parent.conversationID && report.submission.prompt.contains("Review complete"))
    _ = try await f.runtime.execute(.grant(device.id, [.projects, .execute]))
    _ = try await invoke(f.runtime, report.id, "ide__agent_spawn_subagent",
                         ["project_id": project.uuidString, "prompt": "Blocked"], fails: true)
    try await f.runtime.finish(report.id, phase: .interrupted)
}

@Test func chatToolsQueueAndResumeExistingProjectThreads() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    let parent = try await chat(f, device)
    let project = UUID()
    try FileManager.default.createDirectory(at: f.root.appendingPathComponent("workspaces/demo"), withIntermediateDirectories: true)
    _ = try await f.runtime.execute(.link(id: project, folder: "demo"))
    var original = try #require(try await f.send(.submit(.init(workspace: project, provider: .claude,
        model: "project-model", prompt: "Original")), from: device).runs?.first)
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
    _ = try await invoke(f.runtime, worker.id, "ide__assignment_report", ["kind": "update", "message": "Started"])
    _ = try await f.runtime.execute(.grant(device.id, [.projects, .execute]))
    #expect(await f.runtime.runs[worker.id]?.phase == .interrupted)
    #expect(try await f.send(.fetch(worker.id, after: 0), from: device).error != nil)
    try await f.runtime.finish(parent.id, phase: .interrupted)
}
