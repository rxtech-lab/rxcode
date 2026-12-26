import Foundation
import RuntimeHost
import RuntimeProtocol
import Testing

@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_ACP"] == "1"))
func installedOpenCode() async throws {
    let dir = URL(fileURLWithPath: "/work/proof")
    let runtime = try Runtime(root: dir)
    let id = UUID()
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
