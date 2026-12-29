import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
@testable import RxCodeMobile
import RxCodeSync
import XCTest

@MainActor
final class MobileRuntimeTaskTests: XCTestCase {
    private let project = Project(name: "Workspace", path: "work")

    private func makeState(
        permissions: Set<RuntimePermission> = [.projects, .modify, .execute],
        capabilities: Set<RuntimeCapability>? = [.projects, .conversations, .taskBoards, .modifyTaskBoards],
        request: @escaping @MainActor (RuntimeCommand) throws -> RuntimeReply
    ) throws -> MobileAppState {
        let suite = "MobileRuntimeTaskTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let host = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Server")
        try directory.recordContact(with: host, hostName: host.name)
        let status = RuntimeStatus(name: host.name, system: "Linux", architecture: "arm64", version: "1",
            cores: 2, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [.codex],
            permissions: permissions, lingers: true, capabilities: capabilities)
        directory.updateStatus(status, on: host, route: "Direct")
        let session = PairedRuntimeSession(machine: .init(id: host.id, name: host.name, isConnected: true),
                                           directory: directory) { command in
            if case .status = command {
                var reply = RuntimeReply()
                reply.status = status
                return reply
            }
            return try request(command)
        }
        let state = MobileAppState(runtimeSession: session)
        state.projects = [project]
        return state
    }

    func testTaskAndStoryEditsUseAcknowledgedRevisionAndNeverWriteMacCache() async throws {
        var payload: Data?
        var revision: String?
        var writes = 0
        let projectID = project.id
        let state = try makeState { command in
            var reply = RuntimeReply()
            switch command {
            case .taskBoard(let id):
                XCTAssertEqual(id, projectID)
                reply.data = payload
            case .saveTaskBoard(let id, let data, let previous):
                XCTAssertEqual(id, projectID)
                XCTAssertEqual(previous, revision)
                payload = data
                writes += 1
                revision = String(writes)
            default: XCTFail("Unexpected command")
            }
            reply.revision = revision
            return reply
        }
        XCTAssertTrue(state.isTaskSyncReady)
        XCTAssertEqual(state.taskProjects, [project])
        XCTAssertFalse(state.isPaired)
        try await state.loadTaskBoard(projectID: projectID)
        let story = ProjectStory(projectId: projectID, title: "Ship")
        try await state.saveStory(story)
        var task = state.newTaskDraft(projectID: projectID, story: story)
        task.title = "Publish"
        try await state.saveTask(task)
        task.details = "Publish **release**"
        try await state.saveTask(task)
        let target = try XCTUnwrap(state.taskBoard(for: projectID).firstChatColumn?.id)
        XCTAssertFalse(state.moveStartsRun(task, to: target))
        try await state.moveTask(task, to: target)
        try await state.loadTaskBoard(projectID: projectID)
        let loaded = try XCTUnwrap(state.taskBoard(for: projectID).tasks.first)
        XCTAssertEqual(loaded.details, task.details)
        XCTAssertEqual(loaded.status, target)
        XCTAssertEqual(loaded.storyId, story.id)
        try await state.deleteStory(story)
        XCTAssertNil(state.taskBoard(for: projectID).tasks.first?.storyId)
        try await state.deleteTask(loaded)
        XCTAssertEqual(writes, 6)
        XCTAssertTrue(state.taskBoard(for: projectID).tasks.isEmpty)
        XCTAssertTrue(state.cloudTaskBoards.isEmpty)
        XCTAssertNil(state.taskCacheSaveTask)
    }

    func testReadOnlyAndLegacyHostsNeverReceiveWrites() async throws {
        let legacy = try makeState(capabilities: nil) { _ in
            XCTFail("A legacy host cannot decode task commands")
            return RuntimeReply()
        }
        XCTAssertFalse(legacy.isTaskSyncReady)
        XCTAssertFalse(legacy.canModifyTaskBoard)
        let state = try makeState(permissions: [.projects]) { command in
            if case .taskBoard = command { return RuntimeReply() }
            XCTFail("Read-only host received a write")
            return RuntimeReply()
        }
        try await state.loadTaskBoard(projectID: project.id)
        let task = ProjectTask(projectId: project.id, title: "New")
        XCTAssertFalse(state.canEditCard(task))
        do {
            try await state.saveTask(task)
            XCTFail("Expected read-only board")
        } catch is RuntimeFailure {}
        XCTAssertTrue(state.taskBoard(for: project.id).tasks.isEmpty)
    }

    func testWriteFailureKeepsLastAcknowledgedBoard() async throws {
        let task = ProjectTask(projectId: project.id, title: "Original")
        let state = try makeState { command in
            if case .taskBoard = command {
                var reply = RuntimeReply()
                reply.data = try JSONEncoder().encode(TaskBoard(tasks: [task]))
                reply.revision = "previous"
                return reply
            }
            throw RuntimeFailure("Revision changed")
        }
        try await state.loadTaskBoard(projectID: project.id)
        do {
            try await state.deleteTask(task)
            XCTFail("Expected a revision conflict")
        } catch is RuntimeFailure {}
        XCTAssertEqual(state.taskBoard(for: project.id).tasks.map(\.id), [task.id])
        XCTAssertEqual(state.runtimeTaskRevisions[project.id], "previous")
    }

    func testLinkedChatsAreScopedToTheProjectAndLatestTurn() async throws {
        let task = ProjectTask(projectId: project.id, title: "Check")
        var first = RuntimeRun(submission: .init(workspace: project.id, provider: .codex, prompt: "One", taskID: task.id))
        first.phase = .completed
        let followUp = RuntimeRun(submission: .init(workspace: project.id, parent: first.id, provider: .codex,
                                                     prompt: "Two", taskID: task.id))
        let unrelated = RuntimeRun(submission: .init(workspace: UUID(), provider: .codex, prompt: "Other", taskID: task.id))
        let folder = RuntimeWorkspace(id: project.id, path: project.path, branch: "main", revision: nil, dirty: false)
        let state = try makeState { command in
            var reply = RuntimeReply()
            switch command {
            case .workspaces: reply.workspaces = [folder]
            case .taskBoard:
                reply.data = try JSONEncoder().encode(TaskBoard(tasks: [task]))
                reply.revision = "1"
            case .runs: reply.runs = [first, followUp, unrelated]
            case .fetch(let id, _):
                var run = try XCTUnwrap([first, followUp].first { $0.id == id })
                run.events = [.init(id: 1, kind: .text, text: "Result")]
                reply.runs = [run]
            default: XCTFail("Unexpected command")
            }
            return reply
        }
        await state.runtimeSession?.refresh()
        try await state.loadTaskBoard(projectID: project.id)
        XCTAssertEqual(state.taskSessionID(task), first.id.uuidString)
        XCTAssertEqual(state.taskLinkedSessions(task).map(\.id), [first.id.uuidString])
        XCTAssertEqual(state.taskLinkedSessions(task).first?.title, "One")
        XCTAssertTrue(state.isTaskAgentRunning(task))
        let runs = try await state.fetchTaskRuns(task)
        XCTAssertEqual(runs?.map(\.prompt), ["One", "Two"])
        XCTAssertEqual(runs?.map(\.response), ["Result", "Result"])
    }
}
