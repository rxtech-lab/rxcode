import Foundation
import RxCodeCore
import RxCodeSync

extension MobileAppState {
    var taskProjects: [Project] {
        if runtimeSession != nil { return projects }
        if usesCloudTasks { return cloudTaskProjects }
        return hasReceivedInitialSnapshot ? projects : cachedDesktopTaskProjects
    }
    var taskSnapshots: [UUID: MobileTaskBoardSnapshot] { usesCloudTasks ? cloudTaskBoards : taskBoardsByProject }

    func clearCloudTasks() {
        for call in cloudTaskBoardCalls.values { call.task.cancel() }
        cloudTaskBoardCalls = [:]
        cloudTaskProjects = []
        cloudTaskBoards = [:]
        for read in cloudActivityReads.values { read.task.cancel() }
        cloudActivityReads = [:]
        cloudTaskActivityByProject = [:]
        deferredCloudTaskBoardSnapshots = [:]
        pruneTaskCache(keepCloud: false)
    }

    func refreshCloudTaskProjects() async throws {
        guard let cloud = taskCloud, cloud.isSignedIn else { throw AutopilotRemoteError.server("Sign in to view your cloud projects.") }
        try await cloud.refreshProjects()
        cloudTaskProjects = cloud.projects.map { remote in
            let id = cloudTaskProjects.first { $0.cloudId == remote.id }?.id ?? UUID(uuidString: remote.id) ?? UUID()
            return Project(id: id, name: remote.title, path: "", gitHubRepo: remote.repositoryFullName, cloudId: remote.id)
        }
        let ids = Set(cloudTaskProjects.map(\.id))
        cloudTaskBoards = cloudTaskBoards.filter { ids.contains($0.key) }
    }

    /// The board views use one command path; only the storage transport changes.
    func cloudTaskBoardCall(_ request: TaskBoardRequestPayload) async throws -> TaskBoardResultPayload {
        if request.operation == .fetch, let call = cloudTaskBoardCalls[request.projectID],
           call.fetch, call.account == taskCloud?.accountID {
            let result = try await call.task.value
            return TaskBoardResultPayload(clientRequestID: request.clientRequestID, projectID: result.projectID,
                ok: result.ok, errorMessage: result.errorMessage, snapshot: result.snapshot)
        }
        let previous = cloudTaskBoardCalls[request.projectID]?.task
        let id = UUID()
        let accountID = taskCloud?.accountID
        let task = Task { @MainActor in
            _ = await previous?.result
            try Task.checkCancellation()
            guard self.taskCloud?.accountID == accountID else { throw CancellationError() }
            return try await self.performCloudTaskBoardCall(request)
        }
        cloudTaskBoardCalls[request.projectID] = (id, request.operation == .fetch, accountID, task)
        defer {
            if cloudTaskBoardCalls[request.projectID]?.id == id {
                cloudTaskBoardCalls[request.projectID] = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performCloudTaskBoardCall(_ request: TaskBoardRequestPayload) async throws -> TaskBoardResultPayload {
        guard let cloud = taskCloud, cloud.isSignedIn,
              let remoteID = cloudTaskProjects.first(where: { $0.id == request.projectID })?.cloudId else {
            throw AutopilotRemoteError.server("Sign in and refresh this project before editing it.")
        }
        let latestSnapshot = deferredCloudTaskBoardSnapshots[request.projectID] ?? cloudTaskBoards[request.projectID]
        var board = latestSnapshot?.board ?? TaskBoard()
        let viewsKey = cloud.accountID.map { "cloudTaskViews.\($0).\(remoteID)" }
        if latestSnapshot == nil, let viewsKey,
           let data = UserDefaults.standard.data(forKey: viewsKey),
           let views = try? JSONDecoder().decode([TaskSavedView].self, from: data) {
            board.savedViews = views
        }
        var sync = board.cloudSync ?? CloudBoardSyncState()
        switch request.operation {
        case .fetch:
            try await cloud.loadBoard(remoteID)
        case .upsertTask:
            guard var task = request.task else { throw cloudTaskInvalidRequest() }
            if task.parentTaskIds.contains(where: { !board.canLinkTask(task.id, to: $0) }) {
                throw AutopilotRemoteError.server("This parent would create a task dependency cycle.")
            }
            if !board.tasks.contains(where: { $0.id == task.id }) {
                task.sortIndex = board.appendSortIndex(for: task.status)
            }
            let row = try await cloud.saveTask(board.cloudFields(for: task, sync: sync), id: sync.taskRemoteId(task.id), projectID: remoteID)
            sync.tasks[task.id] = CloudItemLink(remoteId: row.id, base: row.fields)
        case .moveTask:
            guard let id = request.taskID, var task = board.tasks.first(where: { $0.id == id }),
                  let status = request.status, let remoteTaskID = sync.taskRemoteId(id) else { throw cloudTaskInvalidRequest() }
            task.status = status
            task.sortIndex = request.sortIndex ?? board.appendSortIndex(for: status)
            try await cloud.saveTask(board.cloudFields(for: task, sync: sync), id: remoteTaskID, projectID: remoteID)
        case .deleteTask:
            guard let id = sync.taskRemoteId(request.taskID) else { throw cloudTaskInvalidRequest() }
            try await cloud.deleteTask(id, projectID: remoteID)
        case .upsertStory:
            guard let story = request.story else { throw cloudTaskInvalidRequest() }
            let row = try await cloud.saveStory(board.cloudFields(for: story), id: sync.storyRemoteId(story.id), projectID: remoteID)
            sync.stories[story.id] = CloudItemLink(remoteId: row.id, base: row.fields)
        case .deleteStory:
            guard let id = sync.storyRemoteId(request.storyID) else { throw cloudTaskInvalidRequest() }
            try await cloud.deleteStory(id, projectID: remoteID)
        case .upsertView:
            // Publish view edits through the account, including the default marker.
            guard let view = request.view else { throw cloudTaskInvalidRequest() }
            board.upsertSavedView(view)

        case .editMetadata:
            throw AutopilotRemoteError.server("Connect to the project's Mac to manage project metadata.")

        case .quickAddTask, .followUp, .fetchRuns:
            throw AutopilotRemoteError.server("Connect to a Mac to use its agent and task runs.")
        }
        guard cloud.isSignedIn else { throw CancellationError() }
        board.cloudSync = sync
        if let remote = cloud.boards[remoteID] {
            board = board.replacingCloudRows(remote, projectID: request.projectID)
        }
        if request.operation == .fetch || request.operation == .upsertView {
            for attempt in 0..<3 {
                guard let remote = try await cloud.savedViews(remoteID, revision: request.operation == .fetch && attempt == 0 ? cloud.boards[remoteID]?.savedViewsRevision : nil) else {
                    // Keep the freshly loaded tasks and cached views available while reporting the sync failure.
                    if request.operation == .fetch {
                        storeTaskBoardSnapshot(MobileTaskBoardSnapshot(projectID: request.projectID, board: board), cloud: true)
                    }
                    throw AutopilotRemoteError.server("Saved views could not sync. Update the Flowcy server, then refresh this board.")
                }
                let local = board.savedViews.map { CloudSavedView(view: $0, sync: board.cloudSync ?? sync) }
                let merged = CloudSavedViews.preservingRemoteScripts(
                    in: CloudSavedViews.merging(local: local, base: board.cloudSync?.savedViewsBase, remote: remote.views),
                    remote: remote.views
                )
                do {
                    if merged != remote.views {
                        _ = try await cloud.saveViews(CloudSavedViews(views: merged, revision: remote.revision), projectID: remoteID)
                    }
                    board.savedViews = merged.map { $0.localView(sync: board.cloudSync ?? sync) }
                    board.cloudSync?.savedViewsBase = merged
                    if let viewsKey { UserDefaults.standard.removeObject(forKey: viewsKey) }
                    break
                } catch where ProjectCloudService.isConflict(error) && attempt < 2 { continue }
            }
        }
        let snapshot = MobileTaskBoardSnapshot(projectID: request.projectID, board: board)
        storeTaskBoardSnapshot(snapshot, cloud: true)
        if request.operation == .fetch { try await refreshEncryptedTaskActivity(projectID: request.projectID) }
        return TaskBoardResultPayload(clientRequestID: request.clientRequestID, projectID: request.projectID, ok: true, snapshot: snapshot, taskID: request.task?.id ?? request.taskID)
    }

    private func cloudTaskInvalidRequest() -> AutopilotRemoteError {
        .server("This item is no longer available. Refresh the task board and try again.")
    }
}
