import XCTest
import RxCodeCore
@testable import RxCode

/// Auto hands permission review to each agent's own auto mode instead of RxCode
/// approving every call (which made Auto behave like Bypass).
final class NativeAutoModeTests: XCTestCase {

    // MARK: - Codex

    func testAutoAsksUserWhenAgentReviewsAuto() async {
        let server = PermissionServer()
        await server.registerSession(sid: "s", projectKey: "p", mode: .auto)
        let (_, stream) = await server.subscribe()
        let decision = Task {
            await server.requestDecision(toolUseId: "edit", sessionId: "s", toolName: "Edit",
                                         toolInput: [:], mode: .auto, agentReviewsAuto: true)
        }
        var iterator = stream.makeAsyncIterator()
        let request = await iterator.next()
        XCTAssertEqual(request?.id, "edit")
        await server.respond(toolUseId: "edit", decision: .deny)
        let resolved = await decision.value
        XCTAssertEqual(resolved, .deny)
    }

    func testLegacyAutoStillApprovesWhenRxCodeOwnsAuto() async {
        let server = PermissionServer()
        await server.registerSession(sid: "s", projectKey: "p", mode: .auto)
        let decision = await server.requestDecision(toolUseId: "edit", sessionId: "s", toolName: "Edit",
                                                    toolInput: [:], mode: .auto)
        XCTAssertEqual(decision, .allow)
    }

    func testClaudeHookDefersOnlyInNativeAutoMode() async {
        let server = PermissionServer()
        await server.registerSession(sid: "s", projectKey: "p", mode: .auto)
        var defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertFalse(defers, "No init event yet")

        await server.recordClaudeCLIPermissionMode(sid: "s", mode: "default")
        defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertFalse(defers, "CLI fell back to Manual")

        await server.recordClaudeCLIPermissionMode(sid: "s", mode: "auto")
        defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertTrue(defers)
        for tool in ["ExitPlanMode", "AskUserQuestion", "mcp__cua_repl__js"] {
            let defersTool = await server.defersToClaudeAutoMode(sessionId: "s", toolName: tool)
            XCTAssertFalse(defersTool, tool)
        }

        await server.registerSession(sid: "s", projectKey: "p", mode: .default)
        defers = await server.defersToClaudeAutoMode(sessionId: "s", toolName: "Bash")
        XCTAssertFalse(defers, "User switched to Ask mid-turn")
    }

    // MARK: - Default mode

    func testDefaultPermissionModeMigratesAskToAutoOnce() {
        let defaults = WorkspaceDefaults(workspaceID: "native-auto-test-\(UUID().uuidString)")
        defer {
            UserDefaults.standard.removeObject(forKey: defaults.key("selectedPermissionMode"))
            UserDefaults.standard.removeObject(forKey: defaults.key("permissionModeAutoDefaultMigrated"))
        }
        defaults.set(PermissionMode.default.rawValue, for: "selectedPermissionMode")
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .auto)

        // A later explicit Ask choice sticks.
        defaults.set(PermissionMode.default.rawValue, for: "selectedPermissionMode")
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .default)
    }

    func testDefaultPermissionModeKeepsOtherChoices() {
        let defaults = WorkspaceDefaults(workspaceID: "native-auto-test-\(UUID().uuidString)")
        defer {
            UserDefaults.standard.removeObject(forKey: defaults.key("selectedPermissionMode"))
            UserDefaults.standard.removeObject(forKey: defaults.key("permissionModeAutoDefaultMigrated"))
        }
        defaults.set(PermissionMode.bypassPermissions.rawValue, for: "selectedPermissionMode")
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .bypassPermissions)
    }

    func testFreshWorkspaceDefaultsToAuto() {
        let defaults = WorkspaceDefaults(workspaceID: "native-auto-test-\(UUID().uuidString)")
        defer { UserDefaults.standard.removeObject(forKey: defaults.key("permissionModeAutoDefaultMigrated")) }
        XCTAssertEqual(AppState.storedPermissionMode(defaults), .auto)
    }

    private func decode(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }
}
