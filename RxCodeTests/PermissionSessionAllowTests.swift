import XCTest
import RxCodeCore
@testable import RxCode

/// Regression: after "Allow this tool for the session" the user must not be prompted
/// again — neither for calls already queued nor for later calls on non-Claude transports.
final class PermissionSessionAllowTests: XCTestCase {

    /// Waits until the server has broadcast `count` requests (i.e. they are pending).
    private func awaitRequests(_ stream: AsyncStream<PermissionRequest>, count: Int) async -> [PermissionRequest] {
        var received: [PermissionRequest] = []
        for await request in stream {
            received.append(request)
            if received.count == count { break }
        }
        return received
    }

    @MainActor
    func testQueuedPermissionFollowsSessionChangesWithoutLosingItsDecision() async throws {
        let app = AppState(startBackgroundServices: false)
        let window = WindowState()
        window.currentSessionId = "pending-turn"
        app.registerLiveWindow(window)
        let server = app.permission
        let turn = UUID()
        _ = await server.beginSDKTurn(turn, mode: .auto)
        let (token, stream) = await server.subscribe()
        let decision = Task {
            await server.requestDecision(toolUseId: "edit", sessionId: "pending-turn", toolName: "Edit",
                                         toolInput: [:], mode: .auto, sdkTurnID: turn)
        }
        var iterator = stream.makeAsyncIterator()
        let pending = await iterator.next()
        await server.unsubscribe(token: token)
        let original = try XCTUnwrap(pending)
        app.queuePermissionRequest(original)
        window.presentedPermissionId = original.id

        app.promoteStreamingThread(from: "pending-turn", to: "native", cwd: "/", in: window)
        app.promoteStreamingThread(from: "native", to: "compacted", cwd: "/", in: window)
        let reopened = WindowState()
        reopened.currentSessionId = "compacted"
        app.registerLiveWindow(reopened)
        for view in [window, reopened] {
            let queued = try XCTUnwrap(view.pendingPermissions.first)
            XCTAssertEqual(queued.promptID, original.promptID)
            XCTAssertTrue(queued.isShown(inSession: view.currentSessionId))
            XCTAssertFalse(queued.isShown(inSession: "pending-turn"))
            XCTAssertFalse(queued.isShown(inSession: "unrelated"))
        }
        XCTAssertEqual(window.presentedPermissionId, original.id)
        let request = try XCTUnwrap(window.pendingPermissions.first)
        await app.respondToPermission(request, decision: .allow, in: window)
        await server.endSDKTurn(turn)
        let outcome = await decision.value
        XCTAssertEqual(outcome, .allow)
        XCTAssertNil(window.presentedPermissionId)
        XCTAssertTrue(reopened.pendingPermissions.isEmpty)
        XCTAssertTrue(app.mobilePendingRequests.isEmpty)
    }

    @MainActor
    func testPlanResponseOnlyResolvesTheOriginatingHelper() async throws {
        let app = AppState(startBackgroundServices: false)
        app.agentBackendOverrides[.claudeCode] = MockAgentBackend(provider: .claudeCode)
        let server = app.permission
        let window = WindowState()
        app.sessionIdRedirect["pending-helper"] = "helper-a"
        app.updateState("helper-a") { $0.providerSessionIds[AgentProvider.claudeCode.rawValue] = "native-helper" }

        for source in ["pending-helper", "native-helper"] {
            let id = "plan-\(source)"
            let waiting = Task {
                await server.requestDecision(toolUseId: id, sessionId: source, toolName: "ExitPlanMode",
                                             toolInput: [:], mode: .plan)
            }
            defer { waiting.cancel() }
            // Plan hooks wait silently, outside the normal permission stream.
            let deadline = ContinuousClock.now + .seconds(2)
            while await server.pendingPlanRequest(toolUseId: id) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let original = await server.pendingPlanRequest(toolUseId: id)
            let promptID = try XCTUnwrap(original?.promptID)

            window.currentSessionId = "helper-b"
            await app.respondToPlanDecision(toolUseId: id, action: .reject, in: window)
            let stillPending = await server.pendingPlanRequest(toolUseId: id)
            XCTAssertEqual(stillPending?.promptID, promptID)

            window.currentSessionId = "helper-a"
            await app.respondToPlanDecision(toolUseId: id, action: .reject, in: window)
            let remaining = await server.pendingPlanRequest(toolUseId: id)
            guard remaining == nil else { return XCTFail("The owning helper could not answer its plan") }
            let decision = await waiting.value
            XCTAssertEqual(decision, .deny)
        }
    }

    func testPlanResponseCannotConsumeAnOrdinaryPermission() async {
        let server = PermissionServer()
        let (_, stream) = await server.subscribe()
        let waiting = Task {
            await server.requestDecision(toolUseId: "same-id", sessionId: "helper", toolName: "Edit",
                                         toolInput: [:], mode: .default)
        }
        _ = await awaitRequests(stream, count: 1)
        let plan = await server.pendingPlanRequest(toolUseId: "same-id")
        XCTAssertNil(plan)
        await server.respond(toolUseId: "same-id", decision: .deny)
        _ = await waiting.value
    }

    func testSessionToolAllowResolvesQueuedSiblingRequests() async {
        let server = PermissionServer()
        let (_, stream) = await server.subscribe()

        let first = Task { await server.requestDecision(toolUseId: "a", sessionId: "s1", toolName: "Edit", toolInput: [:], mode: .default) }
        let second = Task { await server.requestDecision(toolUseId: "b", sessionId: "s1", toolName: "Edit", toolInput: [:], mode: .default) }
        let otherSession = Task { await server.requestDecision(toolUseId: "c", sessionId: "s2", toolName: "Edit", toolInput: [:], mode: .default) }
        _ = await awaitRequests(stream, count: 3)

        let autoResolved = await server.respond(toolUseId: "a", decision: .allowSessionTool)

        XCTAssertEqual(autoResolved, ["b"])
        let firstDecision = await first.value
        let secondDecision = await second.value
        XCTAssertEqual(firstDecision, .allow)
        XCTAssertEqual(secondDecision, .allow)

        // A different session keeps its own prompt.
        await server.respond(toolUseId: "c", decision: .deny)
        let otherDecision = await otherSession.value
        XCTAssertEqual(otherDecision, .deny)
    }

    func testSessionToolAllowSkipsPromptForLaterRequests() async {
        let server = PermissionServer()
        let (_, stream) = await server.subscribe()

        let first = Task { await server.requestDecision(toolUseId: "a", sessionId: "s1", toolName: "Bash", toolInput: [:], mode: .default) }
        _ = await awaitRequests(stream, count: 1)
        await server.respond(toolUseId: "a", decision: .allowSessionTool)
        _ = await first.value

        let later = await server.requestDecision(toolUseId: "b", sessionId: "s1", toolName: "Bash", toolInput: [:], mode: .default)
        XCTAssertEqual(later, .allow)
    }
    func testComputerUseRequiresExplicitGrantEvenInAutoMode() async {
        let server = PermissionServer()
        await server.registerSession(sid: "cua-session", projectKey: "cua-test", mode: .auto)
        let (_, stream) = await server.subscribe()
        let first = Task {
            await server.requestDecision(toolUseId: "cua-first", sessionId: "cua-session",
                                         toolName: "mcp__cua_repl__js", toolInput: [:], mode: .auto)
        }
        let requests = await awaitRequests(stream, count: 1)
        XCTAssertEqual(requests.first?.id, "cua-first")
        await server.respond(toolUseId: "cua-first", decision: .deny)
        let denied = await first.value
        XCTAssertEqual(denied, .deny)

        let retry = Task {
            await server.requestDecision(toolUseId: "cua-retry", sessionId: "cua-session",
                                         toolName: "mcp__cua_repl__js", toolInput: [:], mode: .auto)
        }
        _ = await awaitRequests(stream, count: 1)
        await server.respond(toolUseId: "cua-retry", decision: .allowSessionTool)
        let allowed = await retry.value
        XCTAssertEqual(allowed, .allow)
        let later = await server.requestDecision(toolUseId: "cua-later", sessionId: "cua-session",
                                                toolName: "mcp__cua__click", toolInput: [:], mode: .auto)
        XCTAssertEqual(later, .allow)

        let other = Task {
            await server.requestDecision(toolUseId: "cua-other", sessionId: "another-session",
                                         toolName: "mcp__cua__click", toolInput: [:], mode: .auto)
        }
        _ = await awaitRequests(stream, count: 1)
        await server.respond(toolUseId: "cua-other", decision: .deny)
        let otherDecision = await other.value
        XCTAssertEqual(otherDecision, .deny)
        await server.stop()
    }

    /// Regression: a cancelled turn must not leave a pending entry behind. Codex
    /// request ids restart per process, and a leftover entry with a reused id made
    /// the next computer-use request wait forever without showing a confirmation.
    func testCancelPendingDeniesSessionRequestsAndAllowsFreshPrompt() async {
        let server = PermissionServer()
        let (_, stream) = await server.subscribe()
        var iterator = stream.makeAsyncIterator()

        let stale = Task { await server.requestDecision(toolUseId: "0", sessionId: "old", toolName: "mcp__cua_repl__js", toolInput: [:], mode: .auto) }
        _ = await iterator.next()

        let cancelled = await server.cancelPending(sessionId: "old")
        XCTAssertEqual(cancelled, ["0"])
        let staleDecision = await stale.value
        XCTAssertEqual(staleDecision, .deny)

        let fresh = Task { await server.requestDecision(toolUseId: "0", sessionId: "new", toolName: "mcp__cua_repl__js", toolInput: [:], mode: .auto) }
        let broadcast = await iterator.next()
        XCTAssertEqual(broadcast?.sessionId, "new")
        await server.respond(toolUseId: "0", decision: .allowSessionTool)
        let freshDecision = await fresh.value
        XCTAssertEqual(freshDecision, .allow)
        await server.stop()
    }

    func testCodexPermissionIdsNeverReuseJSONRPCIds() {
        let first = CodexAppServer.permissionToolUseId(params: [:], keys: ["elicitationId"])
        let second = CodexAppServer.permissionToolUseId(params: [:], keys: ["elicitationId"])
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(CodexAppServer.permissionToolUseId(params: ["itemId": .string("item-1")], keys: ["itemId"]), "item-1")
    }

    func testSDKQuestionsRequireAnAnswerInBypassAndExpireWithTheTurn() async {
        let server = PermissionServer()
        let turn = UUID()
        _ = await server.beginSDKTurn(turn, mode: .default)
        var changes = await server.subscribeToChanges().makeAsyncIterator()

        let question = Task {
            await server.requestAskUserAnswers(toolUseId: "question", sessionId: "thread", toolInput: [:], sdkTurnID: turn)
        }
        guard case .queued(let first)? = await changes.next() else {
            await server.stop()
            return XCTFail("The SDK question did not queue")
        }
        let approved = await server.updateSDKTurn(turn, mode: .bypassPermissions)
        XCTAssertTrue(approved.isEmpty)
        let answer: JSONValue = .object(["answers": .object(["Which build?": .string("Debug")])])
        await server.respondAskUserQuestion(toolUseId: first.id, updatedInput: answer)
        let delivered = await question.value
        XCTAssertEqual(delivered, answer)

        let next = Task {
            await server.requestAskUserAnswers(toolUseId: "question", sessionId: "thread", toolInput: [:], sdkTurnID: turn)
        }
        guard case .queued(let second)? = await changes.next() else {
            await server.stop()
            return XCTFail("The next SDK question did not queue")
        }
        XCTAssertNotEqual(first.promptID, second.promptID)
        await server.endSDKTurn(turn)
        guard case .withdrawn(let expired)? = await changes.next() else {
            return XCTFail("The expired question was not withdrawn")
        }
        XCTAssertEqual(expired.promptID, second.promptID)
        let expiredAnswer = await next.value
        XCTAssertNil(expiredAnswer)
        let lateAnswer = await server.requestAskUserAnswers(
            toolUseId: "question", sessionId: "thread", toolInput: [:], sdkTurnID: turn
        )
        XCTAssertNil(lateAnswer)
        await server.stop()
    }

    func testCancelledSDKQuestionWithdrawsWhileItsTurnIsStillRunning() async {
        let server = PermissionServer()
        let turn = UUID()
        _ = await server.beginSDKTurn(turn, mode: .default)
        var changes = await server.subscribeToChanges().makeAsyncIterator()
        let question = Task {
            await server.requestAskUserAnswers(toolUseId: "question", sessionId: "thread", toolInput: [:], sdkTurnID: turn)
        }
        guard case .queued(let pending)? = await changes.next() else {
            await server.stop()
            return XCTFail("The SDK question did not queue")
        }
        question.cancel()
        guard case .withdrawn(let expired)? = await changes.next() else {
            await server.stop()
            return XCTFail("The cancelled question was not withdrawn")
        }
        XCTAssertEqual(expired.promptID, pending.promptID)
        let answer = await question.value
        XCTAssertNil(answer)
        await server.stop()
    }

}
