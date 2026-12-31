import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class ThreadSchedulerTests: XCTestCase {
    private func start(
        _ title: String, in app: AppState, project: Project, threadLabel: String? = nil
    ) async throws -> (window: WindowState, id: UUID, task: Task<Void, Never>) {
        let session = ChatSession(id: UUID().uuidString, projectId: project.id, title: title,
                                  messages: [ChatMessage(role: .user, content: "Prior question")],
                                  agentProvider: .codex, model: "test", threadLabel: threadLabel)
        app.threadStore.upsert(session.summary)
        app.allSessionSummaries.append(session.summary)
        let window = WindowState()
        window.selectedProject = project
        app.switchToSession(session, messages: session.messages, in: window)
        let sent = await app.sendPrompt(title, includeIDEMCP: false, in: window)
        return (window, try XCTUnwrap(sent), try XCTUnwrap(app.sessionStates[session.id]?.streamTask))
    }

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

    func testPersonalAgentDoesNotTakeOrWaitForAThreadSlot() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scheduler = ThreadScheduler(defaults: defaults)
        scheduler.setLimit(1)
        let app = AppState(core: AppCore(threadScheduler: scheduler), persistence: MockAppStatePersistence(),
                           startBackgroundServices: false)
        let agent = AgentProfile(name: "Personal", agent: .init(provider: .codex, model: "test"),
                                 workingDirectory: NSTemporaryDirectory())
        app.agentProfiles = [agent]
        let backend = MockAgentBackend(provider: .codex)
        app.agentBackendOverrides[.codex] = backend

        let conversation = app.agentConversationProject(agent)
        let first = try await start("First", in: app, project: conversation)
        XCTAssertTrue(scheduler.running.isEmpty)
        let projectTurn = UUID()
        XCTAssertNil(scheduler.reserve(projectTurn))
        defer { scheduler.finish(projectTurn) }
        await first.task.value

        let helper = try await start("Helper", in: app, project: app.agentSubagentProject(agent))
        let teammate = try await start("Teammate", in: app, project: conversation, threadLabel: AgentJob.collaborationThreadLabel)
        let personal = try await start("Follow up", in: app, project: conversation)
        XCTAssertEqual(scheduler.position(of: helper.id), 1)
        XCTAssertEqual(scheduler.position(of: teammate.id), 2)
        guard scheduler.position(of: personal.id) == nil else {
            return XCTFail("A personal conversation must start even when the thread limit is full")
        }
        await personal.task.value
        XCTAssertEqual(scheduler.running, [projectTurn])
        XCTAssertEqual(scheduler.queuedCount, 2)
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.streamId), [first.id, personal.id])

        scheduler.finish(projectTurn)
        await helper.task.value
        await teammate.task.value
        let allRequests = await backend.receivedRequests
        XCTAssertEqual(allRequests.map(\.streamId), [first.id, personal.id, helper.id, teammate.id])
        XCTAssertTrue(scheduler.running.isEmpty)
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

        let first = workspace(), second = workspace()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await backend.enqueueScript([.result(sessionId: "failed", isError: true, sideEffect: {
            for await _ in gate {}
        })], forCwd: project.path)
        let (_, running, firstTask) = try await start("First", in: first, project: project)
        let (cancelWindow, cancelled, cancelTask) = try await start("Cancel", in: second, project: project)
        let (nextWindow, next, nextTask) = try await start("Next", in: second, project: project)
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
