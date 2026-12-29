import Foundation
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

extension MobileAppState {
    var canModifyTaskBoard: Bool {
        guard let runtimeSession else { return true }
        return isTaskSyncReady && runtimeSession.status?.allows(.modifyTaskBoards) == true
    }

    func runtimeTaskRuns(_ task: ProjectTask) -> [RuntimeRun] {
        guard let runtimeSession, runtimeSession.status?.allows(.conversations) == true else { return [] }
        return runtimeSession.runs.filter {
            $0.submission.workspace == task.projectId && $0.submission.taskID == task.id
        }.sorted { $0.created < $1.created }
    }

    /// Serialize a project's reads and writes. Each mutation starts from the board
    /// acknowledged by the server, including any prior move in a multi-card drag.
    func runtimeTaskBoardCall(_ payload: TaskBoardRequestPayload, on runtime: PairedRuntimeSession) async throws -> TaskBoardResultPayload {
        let project = payload.projectID
        let previous = runtimeTaskCalls[project]?.task
        let id = UUID()
        let work = Task { @MainActor in
            _ = await previous?.result
            try Task.checkCancellation()
            return try await performRuntimeTaskBoardCall(payload, on: runtime)
        }
        runtimeTaskCalls[project] = (id, work)
        defer { if runtimeTaskCalls[project]?.id == id { runtimeTaskCalls[project] = nil } }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func performRuntimeTaskBoardCall(_ payload: TaskBoardRequestPayload, on runtime: PairedRuntimeSession) async throws -> TaskBoardResultPayload {
        let project = payload.projectID
        func requireAccess() throws {
            try Task.checkCancellation()
            guard isTaskSyncReady, projects.contains(where: { $0.id == project }) else {
                throw RuntimeFailure(String(localized: "This project’s task board is unavailable. Reconnect to the runtime and try again."))
            }
        }
        try requireAccess()
        var board: TaskBoard
        switch payload.operation {
        case .fetch:
            let reply = try await runtime.request(.taskBoard(project))
            guard (reply.data == nil) == (reply.revision == nil) else { throw AutopilotRemoteError.emptyResponse }
            board = try await Task.detached {
                guard let data = reply.data else { return TaskBoard() }
                let board = try JSONDecoder().decode(TaskBoard.self, from: data)
                guard board.schemaVersion == TaskBoard.currentSchemaVersion,
                      board.tasks.allSatisfy({ $0.projectId == project }),
                      board.stories.allSatisfy({ $0.projectId == project }),
                      Set(board.tasks.map(\.id)).count == board.tasks.count,
                      Set(board.stories.map(\.id)).count == board.stories.count else {
                    throw RuntimeFailure(String(localized: "This task board is incompatible with this project."))
                }
                return board
            }.value
            try requireAccess()
            runtimeTaskRevisions[project] = reply.revision
        case .fetchRuns:
            guard let task = taskBoardsByProject[project]?.board.tasks.first(where: { $0.id == payload.taskID }) else {
                throw AutopilotRemoteError.emptyResponse
            }
            var details: [RuntimeRun] = []
            for run in runtimeTaskRuns(task) {
                try Task.checkCancellation()
                if runtime.status?.allows(.conversationHistory) == true {
                    // New hosts return just the latest turn in each conversation summary.
                    let history = try await runtime.history(for: run.conversationID ?? run.id, markRead: false)
                    details += history.filter { $0.submission.workspace == project && $0.submission.taskID == task.id }
                } else if let detail = try await runtime.request(.fetch(run.id, after: 0)).runs?.first, detail.id == run.id {
                    details.append(detail)
                } else {
                    throw AutopilotRemoteError.emptyResponse
                }
                try requireAccess()
            }
            var turns: [TaskRunTurn] = []
            for detail in details.sorted(by: { $0.created < $1.created }) {
                let answer = detail.events.filter { $0.kind == .text }.map(\.text).joined()
                turns.append(TaskRunTurn(id: turns.count, prompt: detail.submission.prompt,
                                         response: answer, didError: detail.phase == .failed))
            }
            return TaskBoardResultPayload(clientRequestID: payload.clientRequestID, projectID: project,
                                          ok: true, taskID: task.id, runs: turns.isEmpty ? nil : turns)
        default:
            guard canModifyTaskBoard, let current = taskBoardsByProject[project]?.board else {
                throw RuntimeFailure(String(localized: "You need project editing access to change this task board."))
            }
            board = current
            try board.applyRuntimeEdit(payload)
            let data = try await Task.detached { [board] in try JSONEncoder().encode(board) }.value
            try requireAccess()
            let reply = try await runtime.request(.saveTaskBoard(project, data: data, revision: runtimeTaskRevisions[project]))
            try requireAccess()
            guard let revision = reply.revision else { throw AutopilotRemoteError.emptyResponse }
            runtimeTaskRevisions[project] = revision
        }
        // This state belongs to one runtime. Never merge into desktop or cloud caches.
        let snapshot = MobileTaskBoardSnapshot(projectID: project, board: board)
        taskBoardsByProject[project] = snapshot
        return TaskBoardResultPayload(clientRequestID: payload.clientRequestID, projectID: project,
                                      ok: true, snapshot: snapshot, taskID: payload.task?.id ?? payload.taskID)
    }
}

private extension TaskBoard {
    mutating func applyRuntimeEdit(_ edit: TaskBoardRequestPayload) throws {
        let invalid = RuntimeFailure(String(localized: "This item has changed. Refresh the task board and try again."))
        switch edit.operation {
        case .upsertTask:
            guard var task = edit.task, task.projectId == edit.projectID,
                  task.storyId == nil || story(id: task.storyId) != nil else { throw invalid }
            if !task.parentTaskIds.allSatisfy({ canLinkTask(task.id, to: $0) }) {
                throw RuntimeFailure(String(localized: "Choose a parent on this board that won’t create a dependency cycle."))
            }
            if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                let stored = tasks[index]
                guard stored.updatedAt == task.updatedAt else { throw invalid }
                task.sortIndex = stored.status == task.status ? stored.sortIndex : appendSortIndex(for: task.status)
                task.updatedAt = .now
                tasks[index] = task
            } else {
                task.sortIndex = appendSortIndex(for: task.status)
                tasks.append(task)
            }
        case .moveTask:
            guard let status = edit.status,
                  let index = tasks.firstIndex(where: { $0.id == edit.taskID }) else { throw invalid }
            let position = edit.sortIndex ?? appendSortIndex(for: status)
            tasks[index].status = status
            tasks[index].sortIndex = position
            tasks[index].updatedAt = .now
        case .deleteTask:
            guard let id = edit.taskID else { throw invalid }
            tasks.removeAll { $0.id == id }
            for index in tasks.indices where tasks[index].parentTaskIds.contains(id) {
                tasks[index].parentTaskIds.removeAll { $0 == id }
            }
        case .upsertStory:
            guard var story = edit.story, story.projectId == edit.projectID else { throw invalid }
            if let index = stories.firstIndex(where: { $0.id == story.id }) {
                guard stories[index].updatedAt == story.updatedAt else { throw invalid }
                story.updatedAt = .now
                stories[index] = story
            } else {
                stories.append(story)
            }
        case .deleteStory:
            guard let id = edit.storyID else { throw invalid }
            stories.removeAll { $0.id == id }
            for index in tasks.indices where tasks[index].storyId == id { tasks[index].storyId = nil }
            for index in savedViews.indices { savedViews[index].storyIds.removeAll { $0 == id } }
        case .upsertView:
            guard let view = edit.view, !view.hasFilterScript else { throw invalid }
            upsertSavedView(view)
        case .editMetadata:
            guard let metadata = edit.metadataEdit else { throw invalid }
            metadata.apply(to: &self)
        case .fetch, .fetchRuns, .quickAddTask, .followUp:
            throw invalid
        }
    }
}
