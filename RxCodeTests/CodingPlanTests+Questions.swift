import XCTest
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    private func observeQuestions() async -> Task<Void, Never> {
        state.registerLiveWindow(window)
        let (_, requests) = await state.permission.subscribe()
        return Task { [state] in
            for await request in requests { state?.queuePermissionRequest(request) }
        }
    }

    private func waitForQuestion() async throws -> PermissionRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while window.pendingPermissions.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(window.pendingPermissions.first)
    }

    func testQuestionWaitsBeyondTurnTimeoutAndAnswerSurvivesReload() async throws {
        let observer = await observeQuestions()
        defer { observer.cancel() }
        let writer = backend(.codex)
        let plan = CodingPlan(id: UUID(), goal: "Save settings", source: "",
                              configuration: .init(planner: planner, reviewers: []))
        let room = CodingPlanRoom(plan)
        let id = plan.id.uuidString
        window.currentSessionId = id
        state.threadStore.upsert(ChatSession(id: id, projectId: project.id, title: "Plan").summary)
        state.codingPlanRooms[plan.id] = room
        let run = UUID()
        room.runID = run
        let questions = CodingPlanQuestions(appState: state, room: room, runID: run)
        room.questions = questions
        defer { questions.close() }
        let input: JSONValue = .object(["question": .string("Where should backups live?"),
                                        "options": .array([.string("Locally"), .string("In the cloud")])])
        await writer.enqueueScript([.init(delay: 0, event: .textDelta("Use local backups."), sideEffect: {
            let request = await writer.receivedRequests.last
            let ask = try XCTUnwrap(request?.askUser)
            let result = try await ask(input)
            XCTAssertEqual(result, "User answered: Locally")
        }), .result(sessionId: "draft")], forCwd: repo.path)
        let turn = Task {
            try await state.planningTurn(model: planner, prompt: plan.prompt(for: .draft), cwd: repo.path,
                                         inactivityTimeout: .milliseconds(250), questions: questions)
        }
        defer { turn.cancel() }
        let pending = try await waitForQuestion()
        XCTAssertEqual(pending.sessionId, id)
        XCTAssertEqual(window.presentedPermissionId, pending.id)
        try await Task.sleep(for: .milliseconds(550))
        await state.respondToAskUserQuestion(toolUseId: pending.id, answers: [0: .single("Locally")], in: window)
        let completed = try await turn.value
        XCTAssertEqual(completed.text, "Use local backups.")
        XCTAssertTrue(window.pendingPermissions.isEmpty)
        let saved = try XCTUnwrap(state.threadStore.codingPlan(for: id))
        XCTAssertEqual(saved.contributions.first?.question, "Where should backups live?")
        XCTAssertEqual(saved.contributions.first?.text, "Locally")
        XCTAssertTrue(saved.prompt(for: .reconcile).contains("Where should backups live?\n\nLocally"))
        XCTAssertTrue(saved.prompt(for: .reply).contains("Where should backups live?\n\nLocally"))
        let requests = await writer.receivedRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertNotNil(requests.first?.ideBridgeCommand)

        var finalTurn = saved
        finalTurn.finish(.reconcile, text: completed.text, at: 0)
        XCTAssertNil(finalTurn.nextStep)
        var withFollowUp = saved
        withFollowUp.contributions.insert(.init(role: "You", model: nil, text: "Also test recovery."), at: 0)
        withFollowUp.finish(.reconcile, text: completed.text, at: 0)
        XCTAssertEqual(withFollowUp.nextStep, .reply)
    }

    func testStoppingOrSkippingAnOpenQuestionLeavesTheDebateResumable() async throws {
        let observer = await observeQuestions()
        defer { observer.cancel() }
        let writer = backend(.codex)
        let input: JSONValue = .object(["question": .string("Which format?"), "options": .array([.string("JSON"), .string("YAML")])])
        for _ in 0..<2 {
            await writer.enqueueScript([.init(delay: 0, event: .textDelta("Draft"), sideEffect: {
                let request = await writer.receivedRequests.last
                _ = try await request?.askUser?(input)
            }), .result(sessionId: "draft")], forCwd: repo.path)
        }
        await answer("Final", using: writer)
        try await state.startCodingPlan(goal: "Save a file", source: "", configuration: .init(planner: planner, reviewers: []),
                                        project: project, worktreePath: nil, worktreeBranch: nil, in: window)
        let id = try XCTUnwrap(window.currentSessionId)
        let room = try XCTUnwrap(state.codingPlanRoom(for: id))
        let first = try await waitForQuestion()
        let stopped = room.task
        room.stop()
        await stopped?.value
        XCTAssertTrue(window.pendingPermissions.isEmpty)
        XCTAssertNil(state.mobilePendingRequests[first.id])
        XCTAssertEqual(room.plan.nextStep, .draft)
        state.resumeCodingPlan(room, cwd: repo.path)
        let second = try await waitForQuestion()
        XCTAssertNotEqual(first.id, second.id)
        await state.skipAskUserQuestion(toolUseId: second.id, in: window)
        await room.task?.value
        XCTAssertNil(room.plan.nextStep)
        XCTAssertNil(room.plan.lastError)
        XCTAssertEqual(room.plan.versions.map(\.markdown), ["Draft", "Final"])
        XCTAssertFalse(room.plan.contributions.contains(where: \.isUserMessage))
    }

    func testReviewerDisconnectingDuringQuestionRetriesWithAnswer() async throws {
        try await checkInterruptedQuestion(reviewer: reviewer, isError: true)
    }

    func testAntigravityEmptyReplyWaitsForPendingAnswerBeforeRetrying() async throws {
        try await checkInterruptedQuestion(reviewer: configureGeminiReviewer(), isError: false)
    }

    private func checkInterruptedQuestion(reviewer: AgentModel, isError: Bool) async throws {
        let observer = await observeQuestions()
        defer { observer.cancel() }
        let writer = backend(.codex), critic = backend(.acp)
        await answer("Draft", using: writer)
        await answer("Review retention", using: writer)
        let (disconnect, signal) = AsyncStream<Void>.makeStream()
        await critic.enqueueScript([.result(sessionId: "disconnected", isError: isError, sideEffect: {
            for await _ in disconnect { break }
        })], forCwd: repo.path)
        await answer("Keep two copies.", using: critic)
        await answer("Final", using: writer)
        try await state.startCodingPlan(goal: "Plan backups", source: "",
            configuration: .init(planner: planner, reviewers: [.init(model: reviewer, prompt: "Check retention.")]),
            project: project, worktreePath: nil, worktreeBranch: nil, in: window)
        let room = try XCTUnwrap(state.codingPlanRoom(for: try XCTUnwrap(window.currentSessionId)))
        defer { signal.finish(); room.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await critic.receivedRequests.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = await critic.receivedRequests.first
        let ask = try XCTUnwrap(request?.askUser)
        let call = Task { try await ask(.object(["question": .string("How many copies?"),
                                                 "options": .array([.string("One"), .string("Two")])])) }
        defer { call.cancel() }
        let pending = try await waitForQuestion()
        signal.finish()
        while await critic.finalizedStreamIDs.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let finished = await critic.finalizedStreamIDs
        XCTAssertEqual(finished, [try XCTUnwrap(request?.streamId)])
        await state.respondToAskUserQuestion(toolUseId: pending.id, answers: [0: .single("Two")], in: window)
        let response = try await call.value
        XCTAssertEqual(response, "User answered: Two")
        await room.task?.value
        let reviews = await critic.receivedRequests
        XCTAssertEqual(reviews.count, 2)
        XCTAssertTrue(reviews.last?.prompt.contains("How many copies?\n\nTwo") == true)
        XCTAssertNotNil(reviews.last?.askUser)
        XCTAssertNil(room.plan.lastError)
        XCTAssertNil(room.plan.nextStep)
        XCTAssertEqual(room.plan.contributions.filter(\.isUserMessage).count, 1)
    }
}
