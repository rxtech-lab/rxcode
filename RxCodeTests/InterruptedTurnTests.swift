import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class InterruptedTurnTests: XCTestCase {
    private let workspace = AppWorkspace(id: UUID().uuidString, name: "Recovery", createdAt: .now, updatedAt: .now)
    private let project = Project(name: "Recovery", path: NSTemporaryDirectory())

    private func openWorkspace() async -> AppState {
        let app = AppState(core: AppCore(), workspace: workspace, startBackgroundServices: false)
        app.projects = [project]
        app.allSessionSummaries = await app.threadStoreReader.loadSummaries()
        return app
    }

    private func window(for session: ChatSession, app: AppState) -> WindowState {
        let window = WindowState()
        window.selectedProject = project
        app.switchToSession(session, messages: session.messages, in: window)
        return window
    }

    private func seed(_ session: ChatSession, in app: AppState) {
        app.threadStore.upsert(session.summary)
        app.allSessionSummaries = [session.summary]
    }

    func testPlanningGoalDoesNotBecomeAnInterruptedChatTurn() async throws {
        let app = await openWorkspace()
        let window = WindowState()
        window.selectedProject = project
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend
        let (draft, releaseDraft) = AsyncStream<Void>.makeStream()
        defer { releaseDraft.finish() }
        await backend.enqueueScript([.assistantText("Draft"), .result(sessionId: "draft", sideEffect: {
            for await _ in draft {}
        })], forCwd: project.path)
        await backend.enqueueScript([.assistantText("Ready for review"), .result(sessionId: "host")], forCwd: project.path)

        let model = AgentModel(provider: .codex, id: "planner", displayName: "Planner")
        try await app.startCodingPlan(goal: "Add search", source: "", configuration: .init(planner: model, reviewers: []),
                                      project: project, worktreePath: nil, worktreeBranch: nil, in: window)
        let id = try XCTUnwrap(window.currentSessionId)
        let room = try XCTUnwrap(app.codingPlanRoom(for: id))
        let summary = try XCTUnwrap(app.allSessionSummaries.first { $0.id == id })
        XCTAssertNotNil(room.runID)
        XCTAssertEqual(app.messages(in: window).map(\.role), [.user])
        await app.loadLegacyTurnOutcome(for: summary)
        XCTAssertEqual(app.allSessionSummaries.first { $0.id == id }?.hasUnfinishedTurn, false)
        XCTAssertFalse(app.isThreadInterrupted(summary))
        XCTAssertEqual(app.mobileSessionSummary(for: id)?.isInterrupted, false)
        let resumed = await app.resumeInterruptedTurn(in: window)
        XCTAssertNil(resumed)

        releaseDraft.finish()
        await room.task?.value
        XCTAssertNil(room.plan.nextStep)
        XCTAssertNil(room.plan.lastError)
        XCTAssertEqual(app.threadStore.fetch(id: id)?.hasUnfinishedTurn, false)
        XCTAssertFalse(app.isThreadInterrupted(summary))
    }

    func testReopeningRepairsPlanOutcomeAndPreservesInterruptedImplementation() async throws {
        let app = await openWorkspace()
        let model = AgentModel(provider: .codex, id: "planner", displayName: "Planner")
        var plan = CodingPlan(id: UUID(), goal: "Add search", source: "", configuration: .init(planner: model, reviewers: []))
        plan.finish(.draft, text: "Search by title")
        plan.finish(.reconcile, text: "Search by title and content")
        let source = ChatSession(id: plan.id.uuidString, projectId: project.id, threadLabel: "Plan")
        let child = ChatSession(id: UUID().uuidString, projectId: project.id, parentThreadId: source.id,
                                threadLabel: ChatSession.implementationLabel)
        app.threadStore.upsert(source.summary)
        try app.threadStore.saveCodingPlan(plan, implementation: child.summary)
        app.threadStore.setTurnOutcome(sessionID: source.id, unfinished: true)
        app.threadStore.setTurnOutcome(sessionID: child.id, unfinished: true)

        let draft = CodingPlan(id: UUID(), goal: "Add filters", source: "", configuration: plan.configuration)
        app.threadStore.upsert(ChatSession(id: draft.id.uuidString, projectId: project.id, threadLabel: "Plan").summary)
        try app.threadStore.saveCodingPlan(draft)

        let reopened = await openWorkspace()
        XCTAssertEqual(reopened.threadStore.fetch(id: draft.id.uuidString)?.hasUnfinishedTurn, false)
        XCTAssertEqual(reopened.threadStore.fetch(id: source.id)?.hasUnfinishedTurn, false)
        XCTAssertEqual(reopened.mobileSessionSummary(for: source.id)?.isInterrupted, false)
        XCTAssertEqual(reopened.mobileSessionSummary(for: child.id)?.isInterrupted, true)
        let implementation = try XCTUnwrap(reopened.allSessionSummaries.first { $0.id == child.id })
        XCTAssertTrue(reopened.isThreadInterrupted(implementation))
        XCTAssertEqual(reopened.threadStore.codingPlan(for: source.id)?.versions.last?.markdown, "Search by title and content")
    }

    func testErrorRetainsIntermediateMessagesAndResumeContinuesTheSameThreadOnce() async throws {
        let id = UUID().uuidString
        let app = await openWorkspace()
        let initial = ChatSession(id: id, projectId: project.id, title: "Recovery test",
                                  messages: [ChatMessage(role: .user, content: "Prior question"),
                                             ChatMessage(role: .assistant, content: "Prior answer", isResponseComplete: true)],
                                  agentProvider: .claudeCode, model: "test", origin: .cliBacked)
        seed(initial, in: app)
        let firstWindow = window(for: initial, app: app)
        let backend = MockAgentBackend(provider: .claudeCode)
        app.agentBackendOverrides[.claudeCode] = backend
        await backend.enqueueScript([
            .systemInit(sessionId: id),
            .init(delay: 0, event: .textDelta("Checking the first file.")),
            .init(delay: 0, event: .toolCallStarted(id: "read", name: "Read")),
            .init(delay: 0, event: .user(.init(toolUseId: "read", content: "file contents", isError: false))),
            .init(delay: 0, event: .textDelta("Checking the second file.")),
            .init(delay: 0, event: .toolCallStarted(id: "search", name: "Grep")),
            .init(delay: 0, event: .user(.init(toolUseId: nil, content: "Connection closed", isError: true))),
            .result(sessionId: id, isError: true)
        ], forCwd: project.path)
        _ = await app.sendPrompt("Check both files", includeIDEMCP: false, in: firstWindow)
        let failedTurn = try XCTUnwrap(app.sessionStates[id]?.streamTask)
        await failedTurn.value

        let reopened = await openWorkspace()
        let summary = try XCTUnwrap(reopened.allSessionSummaries.first)
        XCTAssertEqual(summary.hasUnfinishedTurn, true)
        XCTAssertEqual(reopened.mobileSessionSummary(for: id)?.isInterrupted, true)
        let disk = await reopened.persistence.loadFullSession(summary: summary, cwd: project.path)
        let saved = try XCTUnwrap(disk)
        XCTAssertEqual(saved.messages.map(\.content), [
            "Prior question", "Prior answer", "Check both files", "Checking the first file.",
            "Checking the second file.", "Connection closed"
        ])
        XCTAssertEqual(saved.messages.flatMap(\.toolCalls).map(\.result), ["file contents", "Interrupted"])
        XCTAssertTrue(saved.messages.last?.isError == true)
        XCTAssertFalse(saved.messages.contains(where: \.isStreaming))

        let restoredWindow = window(for: saved, app: reopened)
        restoredWindow.inputText = "Unsent draft"
        reopened.agentBackendOverrides[.claudeCode] = backend
        await backend.enqueueScript([
            .systemInit(sessionId: id), .init(delay: 0, event: .textDelta("Finished checking.")), .result(sessionId: id)
        ], forCwd: project.path)
        let resumed = await reopened.resumeInterruptedTurn(in: restoredWindow)
        XCTAssertNotNil(resumed)
        let resumedTurn = try XCTUnwrap(reopened.sessionStates[id]?.streamTask)
        let duplicate = await reopened.resumeInterruptedTurn(in: restoredWindow)
        XCTAssertNil(duplicate)
        await resumedTurn.value
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.sessionId, id)
        XCTAssertEqual(restoredWindow.inputText, "Unsent draft")
        let completed = try XCTUnwrap(reopened.threadStore.fetch(id: id)?.toSummary())
        XCTAssertEqual(completed.hasUnfinishedTurn, false)
        let final = await reopened.persistence.loadFullSession(summary: completed, cwd: project.path)
        XCTAssertEqual(final?.messages.dropLast().map(\.id), saved.messages.map(\.id))
        XCTAssertEqual(final?.messages.last?.content, "Finished checking.")
    }

    func testExitFlushesBufferedTextAndPreservesAPreInitThreadOnResume() async throws {
        let app = await openWorkspace()
        let stream = UUID()
        let id = "pending-\(stream.uuidString)"
        let initial = ChatSession(id: id, projectId: project.id, title: "Pending request",
                                  messages: [ChatMessage(role: .user, content: "Inspect the build")],
                                  agentProvider: .codex, model: "test", origin: .codexAppServer)
        seed(initial, in: app)
        let first = window(for: initial, app: app)
        app.updateState(id) { $0.isStreaming = true; $0.activeStreamId = stream }
        await app.beginTurnRecovery(sessionID: id, streamID: stream)
        app.applyTextDelta("Inspecting the build.", for: id)
        app.beginToolCall(id: "tool", name: "Read", for: id)
        app.updateState(id) { state in
            state.pendingToolResults = [("tool", "package contents", false)]
            state.needsNewMessage = true
        }
        app.applyTextDelta("Buffered tail", for: id)
        app.startNewChat(in: first)
        app.applyTextDelta(" after switching threads", for: id)
        await app.checkpointActiveTurns()

        let reopened = await openWorkspace()
        let summary = try XCTUnwrap(reopened.allSessionSummaries.first)
        XCTAssertEqual(summary.id, id)
        XCTAssertEqual(summary.hasUnfinishedTurn, true)
        let disk = await reopened.persistence.loadFullSession(summary: summary, cwd: project.path)
        let saved = try XCTUnwrap(disk)
        XCTAssertEqual(saved.messages.map(\.content), ["Inspect the build", "Inspecting the build.", "Buffered tail after switching threads"])
        XCTAssertEqual(saved.messages.flatMap(\.toolCalls).first?.result, "package contents")
        let restored = window(for: saved, app: reopened)
        let nativeID = UUID().uuidString
        let backend = MockAgentBackend(provider: .codex)
        reopened.agentBackendOverrides[.codex] = backend
        await backend.enqueueScript([.systemInit(sessionId: nativeID), .assistantText("Done"), .result(sessionId: nativeID)], forCwd: project.path)
        _ = await reopened.resumeInterruptedTurn(in: restored)
        let task = try XCTUnwrap(reopened.streamState(in: restored).streamTask)
        await task.value
        let requests = await backend.receivedRequests
        XCTAssertNil(requests.first?.sessionId)
        XCTAssertTrue(requests.first?.prompt.contains("Inspect the build") == true)
        XCTAssertTrue(requests.first?.prompt.contains("Buffered tail after switching threads") == true)
        XCTAssertEqual(restored.currentSessionId, nativeID)
        XCTAssertEqual(reopened.threadStore.loadAllSummaries().map(\.id), [nativeID])
        XCTAssertEqual(reopened.threadStore.fetch(id: nativeID)?.hasUnfinishedTurn, false)
        XCTAssertEqual(reopened.streamState(in: restored).messages.filter { $0.role == .user }.count, 1)
    }

    func testResumeRebuildsOversizedRejectedCodexTurnWithoutLosingTranscript() async throws {
        let app = await openWorkspace()
        let id = UUID().uuidString
        let output = "begin" + String(repeating: "x", count: 3_000_000) + "end"
        let messages = [
            ChatMessage(role: .user, content: "Finish the implementation"),
            ChatMessage(role: .assistant, blocks: [.toolCall(ToolCall(id: "read", name: "Read", result: output))]),
            ChatMessage(role: .assistant, content: "Ready to run tests"),
            ChatMessage(role: .assistant, content: "Agent process exited with code -1.\nrmcp::transport::worker: worker quit", isError: true)
        ]
        let session = ChatSession(id: id, projectId: project.id, messages: messages, agentProvider: .codex,
                                  model: "test", origin: .codexAppServer)
        seed(session, in: app)
        let window = window(for: session, app: app)
        app.setTurnUnfinished(true, sessionID: id)
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend
        let replacement = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: replacement), .assistantText("Done"),
                                     .result(sessionId: replacement)], forCwd: project.path)

        _ = await app.resumeInterruptedTurn(in: window)
        let task = try XCTUnwrap(app.streamState(in: window).streamTask)
        await task.value
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.count, 1)
        let sent = try XCTUnwrap(requests.first)
        XCTAssertNil(sent.sessionId)
        XCTAssertLessThan(sent.prompt.unicodeScalars.count, 1_048_576)
        XCTAssertTrue(sent.prompt.contains("Finish the implementation"))
        XCTAssertTrue(sent.prompt.contains("Read: begin"))
        XCTAssertTrue(sent.prompt.contains("end\n\nassistant\nReady to run tests"))
        XCTAssertFalse(sent.prompt.contains("rmcp::transport"))
        XCTAssertEqual(app.messages(in: window).flatMap(\.toolCalls).first?.result, output)
        XCTAssertEqual(window.currentSessionId, replacement)
    }

    func testStoppedCodexThreadResumesAfterDefaultAccountLookupAndRejectsReplacement() async throws {
        let app = await openWorkspace()
        let id = UUID().uuidString
        let nativeID = UUID().uuidString
        let session = ChatSession(id: id, projectId: project.id, messages: [
            ChatMessage(role: .user, content: "Inspect the build")
        ], agentProvider: .codex, model: "test", origin: .codexAppServer)
        seed(session, in: app)
        let window = window(for: session, app: app)
        app.codexInstalled = true
        app.codexSignedIn = true
        let revision = app.agentClientManager.revision
        let stream = UUID()
        app.updateState(id) { state in
            state.isStreaming = true
            state.activeStreamId = stream
        }
        // Older default sessions only recorded the successful CLI login.
        app.recordProviderSessionId(.codex, nativeId: nativeID, threadId: id)
        await app.cancelStreaming(in: window, fireStopHooks: false)
        XCTAssertNil(app.resumeSessionId(for: .codex, threadId: id))

        let executable = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: executable) }
        let script = #"""
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            if msg["method"] == "initialize":
                print(json.dumps({"id": msg["id"], "result": {}}), flush=True)
            elif msg["method"] == "account/read" and msg["params"] == {"refreshToken": False}:
                print(json.dumps({"id": 99, "result": {"account": {"email": "wrong@example.com"}}}), flush=True)
                print(json.dumps({"id": msg["id"], "result": {"account": {"email": "Alice@Example.com"}}}), flush=True)
                break
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        app.codexBinaryPath = executable.path
        // Replace only the transport so the production continuity checks still run.
        let backend = MockAgentBackend(provider: .codex)
        app.sdkBackends[.codex] = backend
        await backend.enqueueScript([.systemInit(sessionId: nativeID), .assistantText("Done"), .result(sessionId: nativeID)],
                                    forCwd: project.path)
        _ = await app.sendPrompt("Continue", includeIDEMCP: false, in: window)
        await app.sessionStates[id]?.streamTask?.value
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.sessionId), [nativeID])
        XCTAssertEqual(window.currentSessionId, id)
        XCTAssertEqual(app.resumeSessionId(for: .codex, threadId: id), nativeID)
        XCTAssertEqual(app.threadStore.scopedSessions(forLocalId: id).last?.accountIdentity, "alice@example.com")
        app.codexDefaultIdentity = (revision, "bob@example.com")
        XCTAssertNil(app.resumeSessionId(for: .codex, threadId: id))
        app.codexDefaultIdentity = (revision - 1, "alice@example.com")
        XCTAssertNil(app.resumeSessionId(for: .codex, threadId: id))
    }

    func testBackgroundQueueUsesTheProvidersNativeSession() async throws {
        let app = await openWorkspace()
        let id = UUID().uuidString
        let nativeID = UUID().uuidString
        let session = ChatSession(id: id, projectId: project.id, messages: [
            ChatMessage(role: .user, content: "Inspect the build")
        ], agentProvider: .codex, model: "test", origin: .codexAppServer)
        seed(session, in: app)
        let window = window(for: session, app: app)
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend
        app.recordProviderSessionId(.codex, nativeId: nativeID, threadId: id)
        window.draftQueues[id] = [QueuedMessage(text: "Continue", attachments: [])]
        await backend.enqueueScript([.systemInit(sessionId: nativeID), .assistantText("Done"), .result(sessionId: nativeID)],
                                    forCwd: project.path)
        await app.processBackgroundQueue(for: id, projectId: project.id, cwd: project.path, in: window)
        await app.sessionStates[id]?.streamTask?.value
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.sessionId), [nativeID])
        XCTAssertEqual(window.currentSessionId, id)
    }

    func testCodexResumePreservesNativeSessionUnlessRolloutIsMissing() async throws {
        for missing in [false, true] {
            let app = await openWorkspace()
            let id = UUID().uuidString
            let error = missing ? "Protocol violation: no rollout found for thread id \(id)"
                : "Agent process exited with code -1.\nrmcp::transport::worker: worker quit"
            let session = ChatSession(id: id, projectId: project.id, messages: [
                ChatMessage(role: .user, content: "Run the checks"),
                ChatMessage(role: .assistant, content: error, isError: true)
            ], agentProvider: .codex, model: "test", origin: .codexAppServer)
            seed(session, in: app)
            let window = window(for: session, app: app)
            app.setTurnUnfinished(true, sessionID: id)
            let backend = MockAgentBackend(provider: .codex)
            app.agentBackendOverrides[.codex] = backend
            await backend.enqueueScript([.systemInit(sessionId: id), .assistantText("Done"), .result(sessionId: id)],
                                        forCwd: project.path)
            _ = await app.resumeInterruptedTurn(in: window)
            let task = try XCTUnwrap(app.streamState(in: window).streamTask)
            await task.value
            let requests = await backend.receivedRequests
            let sent = try XCTUnwrap(requests.last)
            XCTAssertEqual(sent.sessionId, missing ? nil : id)
            XCTAssertEqual(sent.prompt.contains("Interrupted turn:"), missing)
        }
    }

    func testRecoveryBoundsManyBlocksAndKeepsMostRecentProgress() {
        let blocks = (1...100).map { index in
            MessageBlock.toolCall(ToolCall(id: "\(index)", name: "Read", result: String(repeating: "🌱", count: 8000)))
        }
        let turn = [
            ChatMessage(role: .user, content: "Review the build"),
            ChatMessage(role: .assistant, content: "Old progress"),
            ChatMessage(role: .assistant, blocks: blocks + [.text("Latest progress")])
        ]
        let context = AppState.interruptedTurnContext(turn[...])
        XCTAssertLessThan(context.unicodeScalars.count, 100_000)
        XCTAssertTrue(context.hasPrefix("user\nReview the build"))
        XCTAssertTrue(context.contains("[Earlier progress omitted]"))
        XCTAssertFalse(context.contains("Old progress"))
        XCTAssertTrue(context.hasSuffix("Latest progress"))
        XCTAssertFalse(context.contains("�"))
    }

    func testOpenTodosResumeTheSameThreadUntilCompleted() async throws {
        let app = await openWorkspace()
        let id = UUID().uuidString
        let initial = ChatSession(id: id, projectId: project.id, title: "Checklist",
                                  messages: [], agentProvider: .codex, model: "test", origin: .codexAppServer)
        seed(initial, in: app)
        let window = window(for: initial, app: app)
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend
        for status in [TodoItem.Status.inProgress, .completed] {
            let item = TodoItem(id: 1, content: "Verify the build", activeForm: "Verifying", status: status)
            await backend.enqueueScript([
                .systemInit(sessionId: id),
                .init(delay: 0, event: .todoSnapshot(.init(sessionId: id, items: [item]))),
                .assistantText(status == .completed ? "Verified." : "Started."),
                .result(sessionId: id)
            ], forCwd: project.path)
        }

        _ = await app.sendPrompt("Check the build", includeIDEMCP: false, in: window)
        let first = try XCTUnwrap(app.sessionStates[id]?.streamTask)
        await first.value
        // The follow-up may already have finished by the time the first stream exits.
        await app.sessionStates[id]?.streamTask?.value
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.sessionId, id)
        XCTAssertTrue(requests.last?.prompt.contains("- [in_progress] Verify the build") == true)
        XCTAssertEqual(app.threadStore.fetchTodoSnapshot(sessionId: id)?.list.items.first?.status, .completed)
        XCTAssertEqual(app.messages(in: window).filter { $0.role == .user }.map(\.content), ["Check the build"])
        XCTAssertTrue(app.messages(in: window).flatMap(\.toolCalls).contains { $0.name == ToolCall.autoContinueToolName })
    }

    func testUnexpectedEOFIsInterruptedAndDeliberateStopIsSettled() async throws {
        let app = await openWorkspace()
        let id = UUID().uuidString
        let initial = ChatSession(id: id, projectId: project.id, title: "Stop test",
                                  messages: [ChatMessage(role: .user, content: "Previous request")],
                                  agentProvider: .flowcy, model: "test", origin: .legacyRxCode)
        seed(initial, in: app)
        let window = window(for: initial, app: app)
        let backend = MockAgentBackend(provider: .flowcy)
        app.agentBackendOverrides[.flowcy] = backend
        await backend.enqueueScript([.systemInit(sessionId: id), .init(delay: 0, event: .textDelta("Partial reply"))], forCwd: project.path)
        _ = await app.sendPrompt("Continue", includeIDEMCP: false, in: window)
        let task = try XCTUnwrap(app.sessionStates[id]?.streamTask)
        await task.value
        XCTAssertEqual(app.threadStore.fetch(id: id)?.hasUnfinishedTurn, true)
        XCTAssertTrue(app.messages(in: window).contains(where: { $0.content == "Partial reply" }))

        let stream = UUID()
        app.updateState(id) { state in
            state.isStreaming = true
            state.activeStreamId = stream
            state.messages.append(ChatMessage(role: .user, content: "New request"))
        }
        await app.beginTurnRecovery(sessionID: id, streamID: stream)
        app.applyTextDelta("Stopping here", for: id)
        await app.cancelStreaming(in: window, fireStopHooks: false)
        XCTAssertEqual(app.threadStore.fetch(id: id)?.hasUnfinishedTurn, false)
        let resume = await app.resumeInterruptedTurn(in: window)
        XCTAssertNil(resume)
        XCTAssertEqual(app.messages(in: window).last?.content, "Stopping here")
    }

    func testWatchdogCountsOnlyAwakeTimeSinceTheLatestEvent() {
        var state = SessionStreamState()
        let start = SuspendingClock.now
        XCTAssertNil(AppState.timedOutSilence(state, now: start))

        // A maintenance wake can be 1,040 wall seconds into a turn with
        // only 27 seconds of execution time since the last event.
        state.streamingStartDate = Date().addingTimeInterval(-1040)
        state.lastStreamEventAt = start
        XCTAssertNil(AppState.timedOutSilence(state, now: start + .seconds(27)))
        XCTAssertNil(AppState.timedOutSilence(state, now: start + .seconds(599)))
        XCTAssertEqual(AppState.timedOutSilence(state, now: start + .seconds(600)), .seconds(600))

        state.lastStreamEventAt = start + .seconds(590)
        XCTAssertNil(AppState.timedOutSilence(state, now: start + .seconds(600)))
        XCTAssertEqual(AppState.timedOutSilence(state, now: start + .seconds(1200)), .seconds(610))
        state.liveBackgroundTaskIds = ["task"]
        XCTAssertNil(AppState.timedOutSilence(state, now: start + .seconds(1200)))
    }

    func testReplyWithoutResultIsStalledOnlyWhenNothingIsStillRunning() {
        let now = SuspendingClock.now
        var state = SessionStreamState()
        state.messages = [ChatMessage(role: .user, content: "Fix it"),
                          ChatMessage(role: .assistant, content: "Fixed.")]
        state.replyEndedAt = now - .seconds(120)
        XCTAssertTrue(AppState.isStalledAfterReply(state, provider: .claudeCode, now: now))
        XCTAssertFalse(AppState.isStalledAfterReply(state, provider: .codex, now: now))
        XCTAssertFalse(AppState.isStalledAfterReply(state, provider: .claudeCode, now: now - .seconds(1)))

        var stopped = state
        stopped.stalledReplyStreamId = UUID()
        XCTAssertFalse(AppState.isStalledAfterReply(stopped, provider: .claudeCode, now: now))

        var background = state
        background.liveBackgroundTaskIds = ["task"]
        XCTAssertFalse(AppState.isStalledAfterReply(background, provider: .claudeCode, now: now))

        var runningTool = state
        runningTool.messages[1].appendToolCall(ToolCall(id: "build", name: "Bash"))
        XCTAssertFalse(AppState.isStalledAfterReply(runningTool, provider: .claudeCode, now: now))
        runningTool.pendingToolResults = [("build", "ok", false)]
        XCTAssertTrue(AppState.isStalledAfterReply(runningTool, provider: .claudeCode, now: now))

        let boundary = StreamEvent.assistant(AssistantMessage(role: "assistant", content: [], usage: nil))
        XCTAssertTrue(AppState.keepsReplyEnded(boundary))
        XCTAssertFalse(AppState.keepsReplyEnded(.textDelta("more")))
        XCTAssertFalse(AppState.keepsReplyEnded(.toolCallStarted(id: "t", name: "Read")))
    }

    func testStoppingAStalledReplyCompletesTheTurn() async throws {
        let app = await openWorkspace()
        let id = UUID().uuidString
        let initial = ChatSession(id: id, projectId: project.id, title: "Stalled reply",
                                  messages: [ChatMessage(role: .user, content: "Previous request")],
                                  agentProvider: .claudeCode, model: "test", origin: .legacyRxCode)
        seed(initial, in: app)
        let window = window(for: initial, app: app)
        let backend = MockAgentBackend(provider: .claudeCode)
        app.agentBackendOverrides[.claudeCode] = backend
        let usage = UsageInfo(inputTokens: 10, outputTokens: 5, cacheCreationInputTokens: 0, cacheReadInputTokens: 0)
        await backend.enqueueScript([
            .systemInit(sessionId: id),
            .init(delay: 0, event: .textDelta("Fixed the bug.")),
            .init(delay: 0, event: .assistant(AssistantMessage(role: "assistant", content: [], usage: usage))),
            // The watchdog's stop surfaces as a failed result.
            .result(sessionId: id, isError: true, sideEffect: {
                // The mock can enqueue the entire script before the main actor
                // processes the reply. Wait for the same state the watchdog sees.
                let deadline = ContinuousClock.now + .seconds(5)
                while await MainActor.run(body: { app.sessionStates[id]?.replyEndedAt == nil }),
                      ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                await MainActor.run {
                    XCTAssertNotNil(app.sessionStates[id]?.replyEndedAt)
                    let stream = app.sessionStates[id]?.activeStreamId
                    app.sessionStates[id]?.stalledReplyStreamId = stream
                }
            })
        ], forCwd: project.path)
        _ = await app.sendPrompt("Fix the bug", includeIDEMCP: false, in: window)
        let task = try XCTUnwrap(app.sessionStates[id]?.streamTask)
        await task.value

        let state = try XCTUnwrap(app.sessionStates[id])
        XCTAssertFalse(state.isStreaming)
        XCTAssertNil(state.lastTurnError)
        XCTAssertFalse(state.messages.contains(where: \.isError))
        XCTAssertEqual(state.messages.last?.content, "Fixed the bug.")
        XCTAssertEqual(state.messages.last?.isResponseComplete, true)
        XCTAssertEqual(app.threadStore.fetch(id: id)?.hasUnfinishedTurn, false)
    }
}

nonisolated final class AgentProcessLifetimeTests: XCTestCase {
    private func sleeper() -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        return process
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testLosingOwnerPipeStopsOnlyItsAgentGroup() async throws {
        let other = sleeper()
        try AgentProcessLifetime.run(other)
        defer { if other.isRunning { other.terminate() } }

        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/bin/sh")
        agent.arguments = ["-c", "/bin/sleep 30 & wait"]
        try agent.run()
        defer { if agent.isRunning { agent.terminate() } }
        let group = agent.processIdentifier
        XCTAssertEqual(getpgid(group), group)
        try await waitUntil {
            var child: pid_t = 0
            return proc_listchildpids(group, &child, Int32(MemoryLayout<pid_t>.size)) > 0
                && child > 1 && getpgid(child) == group
        }
        let watcher = try XCTUnwrap(AgentProcessLifetime.watch(child: agent.processIdentifier))
        let pipe = try XCTUnwrap(watcher.standardInput as? Pipe)
        // Simulate the kernel closing the app's descriptors without calling
        // cancel, finalize or any of the app delegate's termination hooks.
        try pipe.fileHandleForWriting.close()
        try await waitUntil { !agent.isRunning && !watcher.isRunning }
        try await waitUntil { kill(-group, 0) == -1 && errno == ESRCH }
        XCTAssertEqual(agent.terminationReason, .uncaughtSignal)
        XCTAssertEqual(agent.terminationStatus, SIGKILL)
        XCTAssertTrue(other.isRunning)
    }

    func testNormalAgentExitDisarmsWatcherAndPreservesTerminationHandler() async throws {
        let agent = sleeper()
        let exited = expectation(description: "Provider received agent exit")
        agent.terminationHandler = { _ in exited.fulfill() }
        try agent.run()
        defer { if agent.isRunning { agent.terminate() } }
        let watcher = try XCTUnwrap(AgentProcessLifetime.watch(child: agent.processIdentifier))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(watcher.isRunning)
        agent.terminate()
        await fulfillment(of: [exited], timeout: 5)
        try await waitUntil { !watcher.isRunning }
        XCTAssertEqual(agent.terminationStatus, SIGTERM)
        XCTAssertEqual(watcher.terminationStatus, 0)
    }

    func testRejectsInvalidTargets() {
        for pid in [-1, 0, 1, getpid(), getppid()] {
            XCTAssertThrowsError(try AgentProcessLifetime.watch(child: pid))
        }
    }
}

@MainActor
final class ThreadSchedulerTests: XCTestCase {
    func testPersistenceAndLiveLimitChanges() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scheduler = ThreadScheduler(defaults: defaults)
        XCTAssertEqual(scheduler.limit, 0)
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        XCTAssertNil(scheduler.reserve(a))
        XCTAssertNil(scheduler.reserve(b))
        scheduler.setLimit(1)
        XCTAssertEqual(ThreadScheduler(defaults: defaults).limit, 1)
        XCTAssertNotNil(scheduler.reserve(c))
        XCTAssertNotNil(scheduler.reserve(d))
        scheduler.finish(a)
        XCTAssertEqual(scheduler.running, [b])
        XCTAssertEqual(scheduler.position(of: c), 1)
        scheduler.setLimit(2)
        XCTAssertEqual(scheduler.running, [b, c])
        XCTAssertEqual(scheduler.position(of: d), 1)
        scheduler.finish(a)
        XCTAssertEqual(scheduler.queuedCount, 1)
        scheduler.setLimit(0)
        XCTAssertEqual(scheduler.running, [b, c, d])
        XCTAssertEqual(scheduler.queuedCount, 0)
    }

    func testDebateWaitsBehindChatAndCanBeStoppedBeforeDispatch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scheduler = ThreadScheduler(defaults: defaults)
        scheduler.setLimit(1)
        let chat = UUID()
        XCTAssertNil(scheduler.reserve(chat))
        let workspace = AppWorkspace(id: UUID().uuidString, name: "Plan queue", createdAt: .now, updatedAt: .now)
        let app = AppState(core: AppCore(threadScheduler: scheduler), workspace: workspace, startBackgroundServices: false)
        let project = Project(name: "Queue", path: NSTemporaryDirectory())
        app.projects = [project]
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend
        let model = AgentModel(provider: .codex, id: "planner", displayName: "Planner")
        let key = try await app.startCodingPlan(goal: "Add tests", source: "", configuration: .init(planner: model, reviewers: []),
                                                project: project, worktreePath: nil, worktreeBranch: nil, in: nil)
        let room = try XCTUnwrap(app.codingPlanRoom(for: key))
        let task = try XCTUnwrap(room.task)
        XCTAssertEqual(app.queuePosition(for: key), 1)
        room.stop()
        await task.value
        XCTAssertEqual(scheduler.queuedCount, 0)
        XCTAssertEqual(scheduler.running, [chat])
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
        scheduler.finish(chat)
    }

    func testWaitingTurnsCancelAndAdvanceAcrossWorkspacesAfterFailure() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scheduler = ThreadScheduler(defaults: defaults)
        scheduler.setLimit(1)
        let core = AppCore(threadScheduler: scheduler)
        let backend = MockAgentBackend(provider: .codex)
        let project = Project(name: "Queue", path: NSTemporaryDirectory())
        func workspace() -> AppState {
            let workspace = AppWorkspace(id: UUID().uuidString, name: "Queue", createdAt: .now, updatedAt: .now)
            let app = AppState(core: core, workspace: workspace, startBackgroundServices: false)
            app.projects = [project]
            app.agentBackendOverrides[.codex] = backend
            return app
        }
        func start(_ title: String, in app: AppState) async throws -> (WindowState, UUID, Task<Void, Never>) {
            let session = ChatSession(id: UUID().uuidString, projectId: project.id, title: title,
                                      messages: [ChatMessage(role: .user, content: "Prior question")],
                                      agentProvider: .codex, model: "test")
            app.threadStore.upsert(session.summary)
            app.allSessionSummaries.append(session.summary)
            let window = WindowState()
            window.selectedProject = project
            app.switchToSession(session, messages: session.messages, in: window)
            let sent = await app.sendPrompt(title, includeIDEMCP: false, in: window)
            let id = try XCTUnwrap(sent)
            return (window, id, try XCTUnwrap(app.sessionStates[session.id]?.streamTask))
        }

        let first = workspace(), second = workspace()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await backend.enqueueScript([.result(sessionId: "failed", isError: true, sideEffect: {
            for await _ in gate {}
        })], forCwd: project.path)
        let (_, running, firstTask) = try await start("First", in: first)
        let (cancelWindow, cancelled, cancelTask) = try await start("Cancel", in: second)
        let (nextWindow, next, nextTask) = try await start("Next", in: second)
        let key = try XCTUnwrap(nextWindow.currentSessionId)
        XCTAssertEqual(scheduler.running, [running])
        XCTAssertEqual(scheduler.position(of: cancelled), 1)
        XCTAssertEqual(second.queuePosition(for: key), 2)
        XCTAssertEqual(second.inProgressSessionCount, 0)
        XCTAssertFalse(second.canSteer(in: nextWindow))
        XCTAssertNil(second.sessionStates[key]?.streamingStartDate)
        XCTAssertEqual(second.sidebarRuns(in: nextWindow).first?.status, .queued(1))
        await second.cancelStreaming(in: cancelWindow)
        await cancelTask.value
        XCTAssertEqual(second.queuePosition(for: key), 1)
        XCTAssertEqual(scheduler.running, [running])
        release.finish()
        await firstTask.value
        await nextTask.value
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.streamId), [running, next])
        XCTAssertTrue(scheduler.running.isEmpty)
        XCTAssertEqual(scheduler.queuedCount, 0)
    }
}
