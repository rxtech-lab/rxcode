import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func agentBrowserSharesOnlyTheActivePersonalRun() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    _ = try await fixture.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    #expect(try await fixture.send(.status, from: phone).status?.allows(.agentLiveBrowser) == true)
    _ = try fixture.client("claude", """
        read -r prompt
        printf '%s' "$*" > instructions
        echo '{"type":"system","subtype":"init","session_id":"session"}'
        echo '{"type":"control_request","request_id":"approval","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"check"}}}'
        read -r decision
        echo '{"type":"result","is_error":false,"session_id":"session"}'
        """)
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    let submission = RuntimeSubmission(agent: agent.id, provider: .claude, prompt: "Check")
    let id = try #require(try await fixture.runtime.execute(.submit(submission)).runs?.first?.id)
    let run = try await fixture.wait(id, for: .waiting)
    let folder = fixture.root.appendingPathComponent("agents/\(agent.id)")
    let page = folder.appendingPathComponent(run.browserFrameName)
    let prompt = try String(contentsOf: folder.appendingPathComponent("instructions"), encoding: .utf8)
    #expect(prompt.contains(run.browserFrameName))

    let read = RuntimeCommand.agentBrowserFrame(agent: agent.id, run: id, after: nil)
    let waiting = try await fixture.send(read, from: phone)
    #expect(waiting.error == nil && waiting.data == nil && waiting.revision == nil)
    let jpeg = Data([0xff, 0xd8, 0xff, 1, 0xff, 0xd9])
    try jpeg.write(to: page)
    let first = try await fixture.send(read, from: phone)
    #expect(first.data == jpeg)
    let revision = try #require(first.revision)
    let poll = RuntimeCommand.agentBrowserFrame(agent: agent.id, run: id, after: revision)
    let unchanged = try await fixture.send(poll, from: phone)
    #expect(unchanged.data == nil && unchanged.revision == revision)
    let replacement = Data([0xff, 0xd8, 0xff, 2, 0xff, 0xd9])
    try replacement.write(to: page, options: .atomic)
    let changed = try await fixture.send(poll, from: phone)
    #expect(changed.data == replacement && changed.revision != revision)
    #expect(try await fixture.send(.agentBrowserFrame(agent: UUID(), run: id, after: nil), from: phone).error != nil)
    #expect(try await fixture.send(.agentBrowserFrame(agent: agent.id, run: UUID(), after: nil), from: phone).error != nil)
    _ = try await fixture.runtime.execute(.grant(phone.id, [.status, .projects]))
    #expect(try await fixture.send(read, from: phone).error != nil)
    #expect(try await fixture.send(.status, from: phone).status?.allows(.agentLiveBrowser) == false)

    let approval = try #require(run.pending)
    _ = try await fixture.runtime.execute(.decide(id, approval: approval.id, allow: true))
    _ = try await fixture.wait(id, for: .completed)
    #expect(!FileManager.default.fileExists(atPath: page.path))
    await #expect(throws: RuntimeFailure.self) { try await fixture.runtime.execute(read) }
}

@Test func browserFramesAreBoundedAndNeverFollowLinks() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let command = RuntimeCommand.agentBrowserFrame(agent: UUID(), run: UUID(), after: nil)
    let path = "frame.jpg"
    let file = fixture.root.appendingPathComponent(path)
    let jpeg = Data([0xff, 0xd8, 0xff, 1, 0xff, 0xd9])
    try (jpeg.prefix(3) + Data(repeating: 0, count: RuntimeFileMetadata.maximumChunk) + jpeg.suffix(2)).write(to: file)
    #expect(throws: RuntimeFailure.self) { try Workspace.files(fixture.root, path: path, command: command) }
    try Data("Not an image".utf8).write(to: file)
    #expect(throws: RuntimeFailure.self) { try Workspace.files(fixture.root, path: path, command: command) }
    try jpeg.write(to: file)
    try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("alias"), withDestinationURL: file)
    #expect(throws: RuntimeFailure.self) { try Workspace.files(fixture.root, path: "alias", command: command) }
    try FileManager.default.linkItem(at: file, to: fixture.root.appendingPathComponent("duplicate"))
    #expect(throws: RuntimeFailure.self) { try Workspace.files(fixture.root, path: path, command: command) }
}

@Test func browserFramesExcludeOtherRunKindsAndAreRemovedOnRestart() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    let personal = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "Check"))
    let folder = fixture.root.appendingPathComponent("agents/\(agent.id)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let page = folder.appendingPathComponent(personal.browserFrameName)
    try Data([0xff, 0xd8, 0xff, 1, 0xff, 0xd9]).write(to: page)
    try await fixture.runtime.persist(personal)
    var automation = RuntimeRun(submission: personal.submission)
    automation.automationID = UUID()
    let project = RuntimeRun(submission: .init(workspace: UUID(), agent: agent.id, provider: .claude, prompt: "Check"))
    let assignment = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "Check", delegatedBy: UUID()))
    for run in [automation, project, assignment] {
        #expect(run.browserInstructions.isEmpty)
        try await fixture.runtime.persist(run)
        await #expect(throws: RuntimeFailure.self) {
            try await fixture.runtime.execute(.agentBrowserFrame(agent: agent.id, run: run.id, after: nil))
        }
    }
    _ = try Runtime(root: fixture.root)
    #expect(!FileManager.default.fileExists(atPath: page.path))
}
