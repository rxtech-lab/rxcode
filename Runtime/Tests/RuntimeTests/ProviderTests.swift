import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_ACP"] == "1"))
func installedOpenCode() async throws {
    let dir = URL(fileURLWithPath: "/work/proof")
    let runtime = try Runtime(root: dir)
    let id = UUID()
    _ = try await runtime.execute(.isolate(false, image: nil))
    _ = try await runtime.execute(.link(id: id, folder: "demo"))
    let run = try await runtime.execute(
        .submit(.init(workspace: id, provider: .opencode, prompt: "Write proof.txt")))
    let key = try #require(run.runs?.first?.id)
    var approved = false
    for _ in 0..<300 {
        let snapshot = try await runtime.execute(.fetch(key, after: 0))
        let task = try #require(snapshot.runs?.first)
        if let pending = task.pending {
            _ = try await runtime.execute(.decide(key, approval: pending.id, allow: true))
            approved = true
        }
        if !task.phase.active {
            print(task.events.map(\.text))
            #expect(task.phase == .completed)
            #expect(task.session != nil)
            #expect(approved)
            #expect(task.events.contains { $0.kind == .text && $0.text.contains("verified") })
            #expect(task.events.contains { $0.kind == .changes && $0.text.contains("proof.txt") })
            return
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    _ = try await runtime.execute(.interrupt(key))
    Issue.record("Timed out waiting for OpenCode")
}

@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_MODEL"] == "1"),
    arguments: [RuntimeProvider.claude, .codex])
func installedProvider(_ provider: RuntimeProvider) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = try Runtime(root: root)
    _ = try await runtime.execute(.isolate(false, image: nil))
    let agent = RuntimeAgent(
        id: UUID(), name: "Test", instructions: "Respond briefly.", provider: provider, model: nil)
    _ = try await runtime.execute(.saveAgent(agent))
    let response = try await runtime.execute(
        .submit(.init(agent: agent.id, provider: provider, prompt: "Say hello")))
    let id = try #require(response.runs?.first?.id)
    for _ in 0..<600 {
        let result = try await runtime.execute(.fetch(id, after: 0))
        let run = try #require(result.runs?.first)
        if !run.phase.active {
            print(provider.rawValue, run.events.map(\.text))
            #expect(run.session != nil)
            #expect(run.phase == .completed)
            #expect(run.events.contains { $0.kind == .text && $0.text.contains("verified") })
            return
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    _ = try await runtime.execute(.interrupt(id))
    Issue.record("Provider did not complete")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_ACP_MODELS"] == "1"))
func installedOpenCodeModels() async throws {
    let file = try #require(Workspace.executable("opencode"))
    let probe = ModelProbe(
        provider: .opencode, executable: file, arguments: [], environment: ProcessInfo.processInfo.environment,
        directory: FileManager.default.temporaryDirectory, authenticationMethod: nil)
    let models = try #require(probe.run())
    print(models.map(\.id))
    #expect(!models.isEmpty)
}

@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_NATIVE_MODELS"] == "1"),
    arguments: [RuntimeProvider.codex, .claude])
func installedNativeModels(_ provider: RuntimeProvider) throws {
    let file = try #require(Workspace.executable(provider.rawValue))
    let probe = ModelProbe(
        provider: provider, executable: file, arguments: [], environment: ProcessInfo.processInfo.environment,
        directory: FileManager.default.temporaryDirectory, authenticationMethod: nil)
    let models = try #require(probe.run())
    #expect(!models.isEmpty)
}

/// Run on a machine without GitHub access, such as a new container.
@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_GITHUB"] == "1"),
    arguments: ["https://github.com/octocat/private-example.git", "ssh://git@github.com/octocat/private-example.git"])
func gitHubAsksForSignIn(_ repository: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let runtime = try Runtime(root: root)
    let reply = try await runtime.execute(
        .clone(id: UUID(), repository: repository, folder: "demo", branch: nil))
    print(reply.gitAccess as Any)
    #expect(reply.error != nil)
    #expect(reply.gitAccess?.host == "github.com")
    #expect((reply.gitAccess?.publicKey != nil) == repository.hasPrefix("ssh"))
    let open = try await runtime.execute(
        .clone(id: UUID(), repository: "https://github.com/octocat/Hello-World.git", folder: "hello", branch: nil))
    #expect(open.workspaces?.first?.branch == "master")
}
