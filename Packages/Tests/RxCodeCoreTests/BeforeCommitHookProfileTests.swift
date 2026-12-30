import Foundation
import Testing
@testable import RxCodeCore

struct BeforeCommitHookProfileTests {
    @Test func roundTripsProjectChecksInOrder() throws {
        let id = UUID()
        let hooks = [
            HookProfile(projectId: id, name: "Test", trigger: .beforeCommit, bash: .init(command: "swift test")),
            HookProfile(projectId: id, name: "Lint", trigger: .beforeCommit, action: .lint),
            HookProfile(projectId: id, name: "Review", trigger: .beforeCommit, action: .agentChat,
                        agentChat: .init(prompt: "Review the tests", model: "acp:client::model"))
        ]
        let data = try JSONEncoder().encode(hooks)
        #expect(try JSONDecoder().decode([HookProfile].self, from: data) == hooks)
        #expect(HookAction.lint.fixedTrigger == .beforeCommit)
        #expect(HookAction.agentChat.fixedTrigger == .beforeCommit)
        #expect(HookAction.command.fixedTrigger == nil)
    }

    @Test func legacyCommandsRemainSessionOnly() throws {
        let data = Data("""
        {"id":"\(UUID())","projectId":"\(UUID())","name":"Setup","bash":{"command":"echo hi","workingDirectory":"","environments":[]}}
        """.utf8)
        let hook = try JSONDecoder().decode(HookProfile.self, from: data)
        #expect(hook.trigger == .beforeSessionStart)
        #expect(hook.action == .command)
        #expect(hook.agentChat == nil)
    }
}
