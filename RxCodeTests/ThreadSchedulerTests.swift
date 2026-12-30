import RxCodeCore
import XCTest
@testable import RxCode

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
