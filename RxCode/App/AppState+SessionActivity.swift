import Foundation
import RxCodeChatKit
import RxCodeCore

/// Per-session status that chrome outside the transcript needs: sidebar rows,
/// briefing cards, the menu bar label, the toolbar todo pill.
///
/// Those views used to read `sessionStates` directly. That dictionary is
/// mutated many times per stream event (text-delta flushes, timestamps, tool
/// buffers), and because it is a single observable property, every mutation
/// re-rendered every reader — the whole project tree, every row's eagerly
/// built context menu (hooks + SwiftData fetch), and a full-transcript todo
/// scan per visible row. The cost grew with the number and length of loaded
/// threads, which is why the app got slower the longer it ran.
struct SessionActivity: Equatable {
    var activeStreamId: UUID?
    var agentProvider: AgentProvider?
    var isStreaming = false
    var hasUncheckedCompletion = false
    var isLoadingFromDisk = false
    var hasBackgroundTasks = false
    var lastMessageId: UUID?
    var hasMessages = false
    /// Latest todo list reconstructed from in-memory messages, or `nil` when the
    /// transcript has none (callers fall back to the persisted snapshot).
    var liveTodos: TodoListSnapshot?
    var recordedTodos: TodoListSnapshot?

    /// Cheap summary of a session's transcript tail. Todos are only re-extracted
    /// when this changes (or while the session is streaming, since a tool call's
    /// input/result can change in place).
    struct TodoFingerprint: Equatable {
        let messageCount: Int
        let lastMessageId: UUID?
        let lastMessageBlockCount: Int
        let isStreaming: Bool

        init(_ state: SessionStreamState) {
            messageCount = state.messages.count
            lastMessageId = state.messages.last?.id
            lastMessageBlockCount = state.messages.last?.blocks.count ?? 0
            isStreaming = state.isStreaming
        }
    }
}

extension AppState {
    func usesRemoteRuntime(_ summary: ChatSession.Summary) -> Bool {
        (sessionActivity[summary.id]?.agentProvider ?? summary.agentProvider) == .remote
    }

    func setViewedChat(_ sessionID: String?, for viewID: UUID) {
        if let previous = viewedChatSessions[viewID], previous != sessionID {
            recordDesktopReadReceipts(for: previous)
        }
        viewedChatSessions[viewID] = sessionID
        guard let sessionID else { return }
        markCompletionRead(for: sessionID)
        if let owner = agentContext(forSession: sessionID), owner.role == .conversation {
            markAgentMessagesRead(for: owner.agent.id)
        }
        recordDesktopReadReceipts(for: sessionID)
    }

    private func recordDesktopReadReceipts(for sessionID: String) {
        let id = resolveCurrentSessionId(sessionID)
        guard let messages = sessionStates[id]?.messages else { return }
        let turn = Array(messages.reversed().prefix { $0.role != .user }.reversed())
        if let reply = AssistantReplyReceipt.latestTextMessage(in: turn) {
            NotificationService.shared.markAssistantRepliesRead([.init(messageID: reply.id, text: reply.content)])
        }
        if agentContext(forSession: id)?.role == .conversation {
            NotificationService.shared.markAssistantRepliesRead(ChatTranscriptListItem.agentReplyReceipts(in: turn))
        }
    }

    func isViewingChat(_ sessionID: String) -> Bool {
        let id = resolveCurrentSessionId(sessionID)
        return viewedChatSessions.values.contains { resolveCurrentSessionId($0) == id }
    }

    func markCompletionRead(for sessionID: String) {
        let id = resolveCurrentSessionId(sessionID)
        guard sessionActivity[id]?.hasUncheckedCompletion == true else { return }
        updateState(id) { $0.hasUncheckedCompletion = false }
    }

    /// Called from `sessionStates.didSet`. Flags are projected synchronously
    /// (O(sessions), no transcript work) so status stays exact; todo extraction
    /// is coalesced onto a short timer.
    func sessionStatesDidChange() {
        let previousActivity = sessionActivity
        var next = previousActivity
        var flagsChanged = false
        var streamingChanged = false
        var needsTodoRefresh = false
        var previews: [String: [ComputerUseMonitorWindow]] = [:]
        for (id, state) in sessionStates {
            if state.isStreaming, !state.computerUseWindows.isEmpty {
                previews[id] = state.computerUseWindows
            }
            let previous = next[id]
            let hasBackgroundTasks = !state.liveBackgroundTaskIds.isEmpty
            let lastMessageId = state.messages.last?.id
            let hasMessages = !state.messages.isEmpty
            if previous?.activeStreamId != state.activeStreamId
                || previous?.agentProvider != state.agentProvider
                || previous?.isStreaming != state.isStreaming
                || previous?.hasUncheckedCompletion != state.hasUncheckedCompletion
                || previous?.isLoadingFromDisk != state.isLoadingFromDisk
                || previous?.hasBackgroundTasks != hasBackgroundTasks
                || previous?.lastMessageId != lastMessageId
                || previous?.hasMessages != hasMessages {
                var activity = previous ?? SessionActivity()
                activity.activeStreamId = state.activeStreamId
                activity.agentProvider = state.agentProvider
                activity.isStreaming = state.isStreaming
                activity.hasUncheckedCompletion = state.hasUncheckedCompletion
                activity.isLoadingFromDisk = state.isLoadingFromDisk
                activity.hasBackgroundTasks = hasBackgroundTasks
                activity.lastMessageId = lastMessageId
                activity.hasMessages = hasMessages
                next[id] = activity
                flagsChanged = true
                if (previous?.isStreaming ?? false) != state.isStreaming { streamingChanged = true }
            }
            if state.isStreaming || sessionActivityTodoFingerprints[id] != SessionActivity.TodoFingerprint(state) {
                needsTodoRefresh = true
            }
        }
        if next.count != sessionStates.count {
            for (id, activity) in next where sessionStates[id] == nil {
                // Deleted waiting threads must leave the queue immediately.
                if let stream = activity.activeStreamId, core.threadScheduler.position(of: stream) != nil {
                    core.threadScheduler.finish(stream)
                    recordStreamCompletion(streamId: stream, sessionId: id, assistantText: "", error: "Thread deleted while queued.")
                }
                next.removeValue(forKey: id)
                sessionActivityTodoFingerprints.removeValue(forKey: id)
                if activity.isStreaming { streamingChanged = true }
            }
            flagsChanged = true
        }
        if previews != computerUseWindowsBySession { computerUseWindowsBySession = previews }
        if flagsChanged { sessionActivity = next }
        if streamingChanged {
            scheduleDesktopWidgetUpdate()
            if briefingPlans.contains(where: { plan in
                plan.linkedImplementationIDs.contains { id in
                    (previousActivity[id]?.isStreaming ?? false) != (next[id]?.isStreaming ?? false)
                }
            }) {
                scheduleBriefingPlansRefresh()
            }
        }
        if needsTodoRefresh {
            scheduleSessionActivityTodoRefresh()
        }
    }

    private func scheduleSessionActivityTodoRefresh() {
        sessionActivityTodoRefreshRequested = true
        guard sessionActivityTodoRefreshTask == nil else { return }
        sessionActivityTodoRefreshTask = Task { @MainActor [weak self] in
            repeat {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                self.sessionActivityTodoRefreshRequested = false
                await self.refreshSessionActivityTodos()
            } while self?.sessionActivityTodoRefreshRequested == true
            self?.sessionActivityTodoRefreshTask = nil
        }
    }

    /// Snapshot the message arrays, then replay task tools off the UI thread.
    /// One worker owns publication, so an older scan cannot finish after a newer one.
    private func refreshSessionActivityTodos() async {
        var messages: [String: [ChatMessage]] = [:]
        var fingerprints: [String: SessionActivity.TodoFingerprint] = [:]
        for (id, state) in sessionStates {
            let fingerprint = SessionActivity.TodoFingerprint(state)
            guard state.isStreaming || sessionActivityTodoFingerprints[id] != fingerprint else { continue }
            messages[id] = state.messages
            fingerprints[id] = fingerprint
        }
        guard !messages.isEmpty else { return }
        let snapshots = await Self.extractActivityTodos(from: messages)
        var next = sessionActivity
        var changed = false
        for (id, fingerprint) in fingerprints {
            guard let state = sessionStates[id], SessionActivity.TodoFingerprint(state) == fingerprint else { continue }
            sessionActivityTodoFingerprints[id] = fingerprint
            if next[id]?.liveTodos != snapshots[id] {
                next[id]?.liveTodos = snapshots[id]
                changed = true
            }
        }
        if changed { sessionActivity = next }
    }

    @concurrent
    private static func extractActivityTodos(from messages: [String: [ChatMessage]]) async -> [String: TodoListSnapshot] {
        messages.compactMapValues { TodoExtractor.latestSnapshot(in: $0) }
    }

    /// Streaming flag for the window's current session, read from
    /// `sessionActivity` so callers in view bodies (e.g. `.onChange`) don't
    /// subscribe to every `sessionStates` mutation.
    func isStreamingActivity(in window: WindowState) -> Bool {
        sessionActivity[window.currentSessionId ?? window.newSessionKey]?.isStreaming ?? false
    }

    /// Live todos for a session from the in-memory transcript, if any.
    func liveTodos(forSessionId id: String) -> TodoListSnapshot? {
        sessionActivity[id]?.liveTodos
    }

    func recordTodoSnapshot(_ items: [TodoItem], forSessionId id: String) {
        let sessionId = resolveCurrentSessionId(id)
        let snapshot = threadStore.upsertTodoSnapshot(sessionId: sessionId, items: items)
        publishTodoSnapshot(snapshot, forSessionId: sessionId)
    }

    func latestTodoSnapshot(forSessionId id: String) -> TodoListSnapshot? {
        let sessionId = resolveCurrentSessionId(id)
        let transcript = liveTodos(forSessionId: sessionId)
        let recorded = sessionActivity[sessionId]?.recordedTodos
            ?? todoProgressBySession[sessionId].flatMap { _ in
                threadStore.fetchTodoSnapshot(sessionId: sessionId)?.list
            }
        return TodoListSnapshot.latest(transcript: transcript, recorded: recorded)
    }

    /// Call after moving the persisted row during a session ID transition.
    func moveTodoSnapshotIndex(from oldId: String, to newId: String) {
        guard oldId != newId, todoProgressBySession[oldId] != nil else { return }
        publishTodoSnapshot(nil, forSessionId: oldId)
        publishTodoSnapshot(threadStore.fetchTodoSnapshot(sessionId: newId)?.list, forSessionId: newId)
    }

    private func publishTodoSnapshot(_ snapshot: TodoListSnapshot?, forSessionId id: String) {
        todoProgressBySession[id] = snapshot.map(ChatTodoProgress.init(snapshot:))
        sessionActivity[id]?.recordedTodos = snapshot
    }

    func computerUseWindow(for streamID: UUID) -> ComputerUseMonitorWindow? {
        for (id, windows) in computerUseWindowsBySession where sessionStates[id]?.activeStreamId == streamID {
            return windows.max { $0.observedAt < $1.observedAt }
        }
        return nil
    }

    func computerUseMonitors(forSession id: String) -> [ComputerUseMonitorWindow] {
        computerUseWindowsBySession[id] ?? []
    }

    /// Enabled custom menu rows for `projectId`/`surface`, served from a cache
    /// invalidated by `customMenuItemsRevision` (bumped on every edit).
    func cachedCustomMenuItems(projectId: UUID?, surface: CustomMenuItemRecord.Surface) -> [CustomMenuItemRecord] {
        let revision = customMenuItemsRevision
        let rows: [CustomMenuItemRecord]
        if let cache = customMenuItemsCache, cache.revision == revision {
            rows = cache.rows
        } else {
            rows = threadStore.enabledCustomMenuItems()
            customMenuItemsCache = (revision, rows)
        }
        return rows.filter {
            ($0.projectId == nil || $0.projectId == projectId) && $0.surfaces.contains(surface)
        }
    }
}
