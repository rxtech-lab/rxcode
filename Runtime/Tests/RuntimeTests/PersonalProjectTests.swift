import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func personalChatFindsOnlyNamedRegisteredProjects() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker()
    _ = try f.client("opencode", """
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r new
        rpc_reply "$new" '{"sessionId":"s"}'
        read -r prompt
        echo "$prompt" > "$0.prompt"
        rpc_reply "$prompt" '{"stopReason":"end_turn"}'
        """)
    let agent = try await f.agent()
    let project = UUID()
    for (id, name) in [(project, "github-pm"), (UUID(), "github"), (UUID(), "private")] {
        try FileManager.default.createDirectory(at: f.root.appendingPathComponent("workspaces/" + name),
                                                withIntermediateDirectories: true)
        _ = try await f.runtime.execute(.link(id: id, folder: name))
    }
    let reply = try await f.runtime.execute(.submit(.init(agent: agent.id, provider: .opencode, prompt: "Check GitHub-PM\u{9879}\u{76ee}.")))
    let run = try await f.wait(try #require(reply.runs?.first?.id), for: .completed)
    let command = try #require(f.dockerLog().first { $0.hasPrefix("run ") })
    let path = f.root.appendingPathComponent("workspaces/github-pm").path
    #expect(command.contains("source=\(path),target=\(path),readonly"))
    #expect(!command.contains("workspaces/private") && !command.contains("workspaces/github,"))
    #expect(!command.contains("source=\(f.root.path)/workspaces,"))
    #expect(!command.contains("source=\(f.root.path)/git/"))
    let prompt = try String(contentsOf: f.root.appendingPathComponent("opencode.prompt"), encoding: .utf8)
    #expect(prompt.contains("github-pm") && prompt.contains("read-only"))
    var next = RuntimeRun(submission: .init(agent: agent.id, parent: run.id, provider: .opencode, prompt: "Read the README"))
    next.conversationID = run.conversationID
    #expect(await f.runtime.personalProjects(for: next).mounts == [.init(path)])
    next.conversationID = UUID()
    #expect(await f.runtime.personalProjects(for: next).mounts.isEmpty)
    var other = RuntimeRun(submission: .init(agent: agent.id, provider: .opencode, prompt: "hello"))
    let catalog = await f.runtime.personalProjects(for: other)
    #expect(catalog.instructions.contains("github-pm") && catalog.mounts.isEmpty)
    other.automationID = UUID()
    #expect(await f.runtime.personalProjects(for: other).instructions.isEmpty)
    for submission in [
        RuntimeSubmission(workspace: project, agent: agent.id, provider: .opencode, prompt: "private"),
        RuntimeSubmission(agent: agent.id, provider: .opencode, prompt: "private", delegatedBy: UUID())
    ] {
        #expect(await f.runtime.personalProjects(for: .init(submission: submission)).instructions.isEmpty)
    }
}
