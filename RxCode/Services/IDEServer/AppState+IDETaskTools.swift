import Foundation
import os
import RxCodeCore
import RxCodeSync

extension AppState {
    @MainActor
    func taskToolProjectId(arguments: JSONValue, sessionKey: String) throws -> UUID {
        let explicit = try parseOptionalProjectId(arguments["project_id"]?.stringValue)
        guard let id = explicit ?? threadStore.fetch(id: sessionKey)?.projectId
                ?? allSessionSummaries.first(where: { $0.id == resolveCurrentSessionId(sessionKey) })?.projectId,
              projects.contains(where: { $0.id == id })
        else {
            throw IDEToolError.invalidArguments("Pass a valid project_id or call from a saved project chat.")
        }
        return id
    }

    @MainActor
    func handleCreateTask(arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        let projectId = try taskToolProjectId(arguments: arguments, sessionKey: sessionKey)
        let title = arguments["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let details = arguments["details"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty || !details.isEmpty else {
            throw IDEToolError.invalidArguments("A nonempty title or details is required.")
        }
        await ensureTaskBoardLoaded(for: projectId)
        let storyId: UUID?
        if let raw = arguments["story_id"]?.stringValue {
            guard let id = UUID(uuidString: raw), taskBoard(for: projectId).story(id: id) != nil else {
                throw IDEToolError.invalidArguments("story_id must identify a story in this project.")
            }
            storyId = id
        } else {
            storyId = nil
        }
        let parentTaskIds: [UUID]
        let requestedParents: [String]
        if let entries = arguments["starts_after_task_ids"]?.arrayValue {
            guard entries.allSatisfy({ $0.stringValue != nil }) else {
                throw IDEToolError.invalidArguments("starts_after_task_ids must contain task id strings.")
            }
            requestedParents = entries.compactMap(\.stringValue)
        } else {
            requestedParents = arguments["starts_after_task_id"]?.stringValue.map { [$0] } ?? []
        }
        if !requestedParents.isEmpty {
            await ensureAllTaskBoardsLoaded()
            parentTaskIds = try requestedParents.map { raw in
                guard let id = UUID(uuidString: raw), self.task(id: id) != nil else {
                    throw IDEToolError.invalidArguments("Each starts_after_task_ids entry must identify an existing task. Call ide__get_tasks first.")
                }
                return id
            }
        } else {
            parentTaskIds = []
        }
        // A task's own chat identifies its card even when a follow-up describes
        // the work differently. Content matching also covers a separate chat
        // recording the same request again.
        let resolvedSession = resolveCurrentSessionId(sessionKey)
        let threadTask = taskBoard(for: projectId).tasks.first { task in
            task.sessionKey.map { resolveCurrentSessionId($0) == resolvedSession } ?? false
        }
        if let existing = threadTask ?? matchingTask(projectId: projectId, title: title, details: details, storyId: storyId) {
            return jsonTextResult(.object([
                "id": .string(existing.id.uuidString),
                "project_id": .string(projectId.uuidString),
                "story_id": existing.storyId.map { .string($0.uuidString) } ?? .null,
                "title": .string(existing.title),
                "already_exists": .bool(true),
            ]))
        }
        let task: ProjectTask
        if title.isEmpty {
            task = quickAddTask(text: details, projectId: projectId, storyId: storyId,
                                parentTaskIds: parentTaskIds, sourceSessionKey: sessionKey)
        } else {
            let story = taskBoard(for: projectId).story(id: storyId)
            task = ProjectTask(
                projectId: projectId,
                storyId: storyId,
                parentTaskIds: parentTaskIds,
                title: title,
                details: details,
                status: taskBoard(for: projectId).firstColumn.id,
                version: story?.version,
                milestone: story?.milestone,
                agent: defaultTaskAgent(),
                sourceSessionKey: sessionKey
            )
            upsertTask(task)
        }
        return jsonTextResult(.object([
            "id": .string(task.id.uuidString),
            "project_id": .string(projectId.uuidString),
            "story_id": storyId.map { .string($0.uuidString) } ?? .null,
            "starts_after_task_id": (self.task(id: task.id)?.parentTaskId).map { .string($0.uuidString) } ?? .null,
            "starts_after_task_ids": .array((self.task(id: task.id)?.parentTaskIds ?? []).map { .string($0.uuidString) }),
            "title": .string(task.title),
        ]))
    }

    func parseTaskId(_ arguments: JSONValue) throws -> ProjectTask {
        guard let raw = arguments["task_id"]?.stringValue, let id = UUID(uuidString: raw) else {
            throw IDEToolError.invalidArguments("A valid task_id is required.")
        }
        guard let task = task(id: id) else {
            throw IDEToolError.invalidArguments("No task with id \(raw). Call ide__get_tasks first.")
        }
        return task
    }

    func taskJSON(_ task: ProjectTask) -> [String: JSONValue] {
        let board = taskBoard(for: task.projectId)
        let column = board.column(for: task.status)
        return [
            "id": .string(task.id.uuidString),
            "project_id": .string(task.projectId.uuidString),
            "project_name": projects.first(where: { $0.id == task.projectId }).map { .string($0.name) } ?? .null,
            "story_id": task.storyId.map { .string($0.uuidString) } ?? .null,
            "parent_task_id": task.parentTaskId.map { .string($0.uuidString) } ?? .null,
            "parent_task_ids": .array(task.parentTaskIds.map { .string($0.uuidString) }),
            "title": .string(task.title),
            "details": .string(task.details),
            "tags": .array(task.tags.map { .string($0) }),
            "priority": task.priority.map { .string($0.rawValue) } ?? .null,
            "version": task.version.map { .string($0) } ?? .null,
            "milestone": task.milestone.map { .string($0) } ?? .null,
            "type_id": task.typeId.map { .string($0.uuidString) } ?? .null,
            "status": .string(column.id.rawValue),
            "column": .string(column.name),
            "is_done": .bool(column.countsAsDone),
            "is_running": .bool(isAgentRunning(for: task)),
            "thread_id": chatSessionId(for: task).map { .string($0) } ?? .null,
            "agent_provider": task.agent.provider.map { .string($0.rawValue) } ?? .null,
            "agent_model": task.agent.model.map { .string($0) } ?? .null,
            "attention_reason": task.attentionReason.map { .string($0) } ?? .null,
            "updated_at": .string(ISO8601DateFormatter().string(from: task.updatedAt)),
        ]
    }

    @MainActor
    func handleGetTasks(arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        let storyId: UUID?
        if let raw = arguments["story_id"]?.stringValue {
            guard let id = UUID(uuidString: raw) else {
                throw IDEToolError.invalidArguments("story_id must be a UUID.")
            }
            storyId = id
        } else {
            storyId = nil
        }
        let projectIds: [UUID]
        if storyId != nil, try parseOptionalProjectId(arguments["project_id"]?.stringValue) == nil {
            // A linked story spans several boards; read all of them.
            await ensureAllTaskBoardsLoaded()
            projectIds = Array(taskBoards.keys)
        } else {
            projectIds = [try taskToolProjectId(arguments: arguments, sessionKey: sessionKey)]
        }
        let status = arguments["status"]?.stringValue.map { TaskStatus(rawValue: $0) }

        var tasks: [ProjectTask] = []
        for projectId in projectIds {
            await ensureTaskBoardLoaded(for: projectId)
            let board = taskBoard(for: projectId)
            tasks += board.tasks.filter { task in
                (storyId == nil || task.storyId == storyId)
                    && (status == nil || board.resolvedStatus(of: task) == status)
            }
        }
        tasks.sort { ($0.projectId.uuidString, $0.sortIndex) < ($1.projectId.uuidString, $1.sortIndex) }
        return jsonTextResult(.array(tasks.map { .object(taskJSON($0)) }))
    }

    @MainActor
    func handleRunTask(arguments: JSONValue) async throws -> JSONValue {
        var task = try parseTaskId(arguments)
        if isAgentRunning(for: task) {
            throw IDEToolError.handlerFailed("The task's agent is already running. Poll ide__get_task_status instead.")
        }
        let board = taskBoard(for: task.projectId)

        if let prompt = arguments["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prompt.isEmpty {
            guard chatSessionId(for: task) != nil else {
                throw IDEToolError.invalidArguments("prompt needs a task that already has a thread. Omit prompt to start its first run.")
            }
            guard await sendTaskFollowUp(task, text: prompt) else {
                throw IDEToolError.handlerFailed("Could not send the follow-up to the task's thread.")
            }
            return jsonTextResult(.object(taskJSON(self.task(id: task.id) ?? task)))
        }

        guard let chatColumn = board.firstChatColumn else {
            throw IDEToolError.handlerFailed("This project's board has no column that starts a chat.")
        }
        if board.isStatusLocked(task) {
            throw IDEToolError.handlerFailed("The task is owned by its running agent.")
        }

        let providerOverride: AgentProvider?
        if let raw = arguments["provider"]?.stringValue {
            guard let provider = AgentProvider(rawValue: raw) else {
                throw IDEToolError.invalidArguments("provider must be one of: \(AgentProvider.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            providerOverride = provider
        } else {
            providerOverride = nil
        }
        let modelOverride = arguments["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        if providerOverride != nil || !(modelOverride ?? "").isEmpty {
            if let providerOverride, providerOverride != task.agent.provider {
                task.agent.model = nil
                task.agent.effort = nil
            }
            task.agent.provider = providerOverride ?? task.agent.provider
            if let modelOverride, !modelOverride.isEmpty { task.agent.model = modelOverride }
        }
        if !task.agent.isAssigned {
            let fallback = defaultTaskAgent()
            task.agent.provider = fallback.provider
            task.agent.model = fallback.model
        }
        guard task.agent.isAssigned else {
            throw IDEToolError.handlerFailed("No agent is assigned to the task and no default task agent is configured.")
        }

        if let device = otherRunDeviceName(for: task) {
            throw IDEToolError.handlerFailed("The task is already running on \(device).")
        }
        if board.resolvedStatus(of: task) == chatColumn.id {
            // Already sitting in the chat column without a live run (e.g. a
            // released run): moving it there again would not dispatch.
            task = claimedForThisDevice(task)
            upsertTask(task)
            Task { await startTask(task) }
        } else {
            upsertTask(task)
            moveTask(self.task(id: task.id) ?? task, to: chatColumn.id)
        }
        var result = taskJSON(self.task(id: task.id) ?? task)
        result["dispatched"] = .bool(true)
        return jsonTextResult(.object(result))
    }

    @MainActor
    func handleGetTaskStatus(arguments: JSONValue) async throws -> JSONValue {
        let task = try parseTaskId(arguments)
        var result = taskJSON(task)
        let limit = max(0, min(Int(arguments["message_limit"]?.numberValue ?? 5), 50))
        if limit > 0, let messages = await taskRunMessages(for: task) {
            let iso = ISO8601DateFormatter()
            result["messages"] = .array(messages.suffix(limit).compactMap { msg in
                let text = msg.blocks.compactMap(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
                guard !text.isEmpty else { return nil }
                return .object([
                    "role": .string(msg.role.rawValue),
                    "text": .string(text),
                    "timestamp": .string(iso.string(from: msg.timestamp)),
                ])
            })
        }
        return jsonTextResult(.object(result))
    }
}
