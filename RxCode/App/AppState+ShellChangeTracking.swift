import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

// MARK: - Non-Blocking Shell & Structured File Change Tracking

extension AppState {

    /// Returns the root PID of a subprocess dedicated to this stream.
    func streamRootPid(provider: AgentProvider, streamId: UUID) async -> Int32? {
        // SDK clients own their subprocesses and do not publish a per-turn PID.
        nil
    }

    /// Registers a newly started stream with the workspace's `WorkspaceChangeTracker`.
    ///
    /// Registration is fire-and-forget: `streamDidStart` can seed its baseline
    /// ledger with git, and the caller (`processStream`) must not wait on that
    /// before consuming agent events. Otherwise a slow or wedged git call leaves
    /// the thread spinning forever with no messages, no pending→real session
    /// promotion, and no inactivity watchdog. Shell spans opened before the
    /// registration lands already fall back to the workspace root / span PID.
    func shellTrackerBeginStream(
        streamId: UUID,
        sessionKey: String,
        cwd: String,
        agentProvider: AgentProvider
    ) {
        sessionStates[sessionKey, default: SessionStreamState()].activeStreamCwd = cwd
        #if os(macOS)
        guard !cwd.isEmpty else { return }
        shellTrackerBeginTasks[streamId] = Task { [weak self] in
            guard let tracker = await WorkspaceChangeTrackerRegistry.shared.tracker(for: cwd) else { return }
            let initialPid = await self?.streamRootPid(provider: agentProvider, streamId: streamId)
            // The session may have been promoted (pending → real) while this
            // registration was queued; register under the live key so a rename
            // that already ran on the tracker isn't undone.
            let liveKey = self?.resolveCurrentSessionId(sessionKey) ?? sessionKey
            await tracker.streamDidStart(
                streamId: streamId,
                sessionKey: liveKey,
                cwd: cwd,
                rootPid: initialPid
            )
            if initialPid == nil, agentProvider != .localAgent, agentProvider != .flowcy, agentProvider != .remote {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let self,
                      let spawnedPid = await self.streamRootPid(provider: agentProvider, streamId: streamId)
                else { return }
                await tracker.updateStreamRootPid(streamId: streamId, rootPid: spawnedPid)
            }
        }
        #endif
    }

    /// Keeps active shell spans and in-flight detection tasks aligned when a
    /// `pending-…` or `compact_boundary` session key is promoted to a new id.
    func shellTrackerRenameSession(from oldKey: String, to newKey: String, cwd: String) {
        guard !oldKey.isEmpty, !newKey.isEmpty, oldKey != newKey else { return }
        if let tasks = pendingShellDetectionTasks.removeValue(forKey: oldKey), !tasks.isEmpty {
            var merged = pendingShellDetectionTasks[newKey] ?? [:]
            for (id, task) in tasks { merged[id] = task }
            pendingShellDetectionTasks[newKey] = merged
        }
        #if os(macOS)
        guard !cwd.isEmpty else { return }
        Task {
            guard let tracker = await WorkspaceChangeTrackerRegistry.shared.tracker(for: cwd) else { return }
            await tracker.renameSession(from: oldKey, to: newKey)
        }
        #endif
    }

    /// Cleans up per-stream tracker state after all pending tool-result detections drain.
    func shellTrackerEndStream(streamId: UUID, sessionKey: String, cwd: String) {
        #if os(macOS)
        guard !cwd.isEmpty else { return }
        let beginTask = shellTrackerBeginTasks.removeValue(forKey: streamId)
        Task { @MainActor [weak self] in
            await beginTask?.value
            await self?.awaitPendingShellDetections(for: sessionKey)
            guard let tracker = await WorkspaceChangeTrackerRegistry.shared.tracker(for: cwd) else { return }
            await tracker.streamDidEnd(streamId: streamId)
        }
        #endif
    }

    /// Opens or updates an active shell execution span without delaying execution.
    func shellTrackerUpsertToolSpan(
        id: String,
        name: String,
        input: [String: JSONValue],
        sessionKey: String
    ) {
        #if os(macOS)
        let probe = ToolCall(id: id, name: name, input: input)
        guard probe.isShellExecutionTool else { return }
        let resolvedKey = resolveCurrentSessionId(sessionKey)
        guard let state = sessionStates[resolvedKey],
              let streamId = state.activeStreamId,
              let rootCwd = state.activeStreamCwd,
              !rootCwd.isEmpty else { return }
        let command = probe.shellCommandString
        let effectiveCwd = probe.shellWorkingDirectory ?? rootCwd
        let scriptPath = probe.referencedScriptPath
        let provider = state.agentProvider ?? selectedAgentProvider

        Task { [weak self] in
            guard let tracker = await WorkspaceChangeTrackerRegistry.shared.tracker(for: rootCwd) else { return }
            let pid = await self?.streamRootPid(provider: provider, streamId: streamId)
            await tracker.upsertShellSpan(
                streamId: streamId,
                sessionKey: resolvedKey,
                toolUseId: id,
                command: command,
                cwd: effectiveCwd,
                rootPid: pid,
                extraScriptPath: scriptPath
            )
        }
        #endif
    }

    /// Persists structured `Edit`/`MultiEdit`/`Write` file edits with external-interleaving
    /// detection and synchronizes the workspace rolling ledger so subsequent shell commands
    /// in the same turn only see deltas beyond the structured edit.
    func persistStructuredFileEdits(
        _ infos: [(path: String, hunks: [PreviewFile.EditHunk], kind: DetectedFileChangeKind)],
        state: SessionStreamState,
        sessionKey: String
    ) {
        guard !infos.isEmpty else { return }
        let cwd = state.activeStreamCwd
        let originals = state.editingFileSnapshots
        let previousSteps = state.latestStepSnapshots
        let taskId = UUID()
        let task = Task { [weak self] in
            defer { self?.removePendingShellDetectionTask(id: taskId, initialSessionKey: sessionKey) }
            let edits = await Task.detached(priority: .userInitiated) {
                let edits = infos.map { info in
                    let modified = try? String(contentsOfFile: info.path, encoding: .utf8)
                    return PendingFileEdit(
                        path: info.path, hunks: info.hunks, containsWrite: info.kind == .created,
                        originalContent: originals[info.path] ?? nil,
                        modifiedContent: info.kind == .deleted ? "" : modified,
                        stepBeforeContent: previousSteps[info.path] ?? nil,
                        isDeleted: info.kind == .deleted, isAmbiguous: false
                    )
                }
                if let cwd, !cwd.isEmpty,
                   let tracker = await WorkspaceChangeTrackerRegistry.shared.tracker(for: cwd) {
                    for edit in edits {
                        await tracker.recordStructuredEdit(
                            path: edit.path, modifiedContent: edit.isDeleted ? nil : edit.modifiedContent
                        )
                    }
                }
                return edits
            }.value
            guard let self else { return }
            let key = self.resolveCurrentSessionId(sessionKey)
            do {
                let saved = try await self.threadStore.fileEditWriter.record(edits, sessionId: key)
                guard !saved.paths.isEmpty else { return }
                let current = self.resolveCurrentSessionId(key)
                self.recordThreadFileEdits(sessionId: current, paths: saved.paths)
                self.broadcastMobileFileEditsChanged(sessionID: current, savedCount: saved.count)
            } catch {
                self.logger.error("Saving structured file edits failed: \(error.localizedDescription)")
            }
        }
        registerPendingShellDetectionTask(task, id: taskId, sessionKey: sessionKey)
    }

    /// Completes a shell tool execution span when its `tool_result` arrives, attributes
    /// workspace file changes per thread, attaches compact file-change diffs directly to
    /// the `ToolCall` in chat ("show on each detect"), and records `ThreadFileEdit` rows.
    func handleCompletedShellToolCallIfNeeded(
        call: ToolCall?,
        sessionKey: String,
        state: SessionStreamState
    ) {
        #if os(macOS)
        guard let call,
              call.isShellExecutionTool,
              let streamId = state.activeStreamId,
              let rootCwd = state.activeStreamCwd,
              !rootCwd.isEmpty else { return }

        let toolUseId = call.id
        let fallbackCommand = call.shellCommandString
        let effectiveCwd = call.shellWorkingDirectory ?? rootCwd
        let scriptPath = call.referencedScriptPath
        let provider = state.agentProvider ?? selectedAgentProvider
        let initialKey = sessionKey
        let taskId = UUID()

        let task = Task { @MainActor [weak self] in
            defer { self?.removePendingShellDetectionTask(id: taskId, initialSessionKey: initialKey) }
            guard let self,
                  let tracker = await WorkspaceChangeTrackerRegistry.shared.tracker(for: rootCwd) else { return }
            let pid = await self.streamRootPid(provider: provider, streamId: streamId)
            let currentKey = self.resolveCurrentSessionId(initialKey)
            let detected = await tracker.endShellSpan(
                streamId: streamId,
                sessionKey: currentKey,
                toolUseId: toolUseId,
                fallbackCommand: fallbackCommand,
                cwd: effectiveCwd,
                rootPid: pid,
                extraScriptPath: scriptPath
            )

            await self.persistDetectedEdits(
                detected, toolUseId: toolUseId, isShell: true, sessionKey: self.resolveCurrentSessionId(initialKey)
            )
        }
        registerPendingShellDetectionTask(task, id: taskId, sessionKey: sessionKey)
        #endif
    }

    /// Codex can finish a turn without item/completed for nested exec commands and patches.
    /// Drain genuine results first, then reconcile only this turn's outstanding items.
    func reconcileCodexChanges(sessionKey: String, streamId: UUID, firstResponseIndex: Int) async {
        flushPendingUpdates(for: sessionKey, forceText: true)
        guard let state = sessionStates[sessionKey], state.activeStreamId == streamId,
              let cwd = state.activeStreamCwd else { return }
        let calls = state.messages.dropFirst(firstResponseIndex).flatMap(\.toolCalls).filter {
            $0.result == nil && !$0.isError && ($0.isShellExecutionTool || !$0.fileChangeDiffs.isEmpty)
        }
        guard !calls.isEmpty else { return }
        await shellTrackerBeginTasks[streamId]?.value
        await awaitPendingShellDetections(for: sessionKey)
        guard let tracker = await WorkspaceChangeTrackerRegistry.shared.tracker(for: cwd),
              sessionStates[sessionKey]?.activeStreamId == streamId else { return }
        let changes = await tracker.reconcileUnfinishedTools(calls, streamId: streamId, sessionKey: sessionKey)
        guard sessionStates[sessionKey]?.activeStreamId == streamId else { return }
        for call in calls {
            guard let edits = changes[call.id] else { continue }
            await persistDetectedEdits(edits, toolUseId: call.id, isShell: call.isShellExecutionTool, sessionKey: sessionKey)
        }
    }

    private func persistDetectedEdits(
        _ detected: [WorkspaceDetectedEdit], toolUseId: String, isShell: Bool, sessionKey: String
    ) async {
        guard !detected.isEmpty else { return }
        guard let batch = await threadStore.fileEditWriter.recordDetected(
            detected, sessionId: sessionKey, shellToolId: isShell ? toolUseId : nil
        ) else { return }
        let resolvedKey = resolveCurrentSessionId(sessionKey)
        guard sessionStates[resolvedKey] != nil else { return }
        updateState(resolvedKey) { sessionState in
            for edit in batch.edits {
                if sessionState.editingFileSnapshots[edit.path] == nil {
                    sessionState.editingFileSnapshots[edit.path] = edit.beforeContent
                }
                sessionState.latestStepSnapshots[edit.path] = edit.afterContent
            }
            for msgIdx in sessionState.messages.indices.reversed() {
                guard let blockIdx = sessionState.messages[msgIdx].toolCallIndex(id: toolUseId) else {
                    continue
                }
                // Keep a recovered call through finalizeToolCalls without inventing command output.
                if sessionState.messages[msgIdx].blocks[blockIdx].toolCall?.result == nil {
                    sessionState.messages[msgIdx].blocks[blockIdx].toolCall?.result = ""
                }
                if let input = batch.toolInput {
                    sessionState.messages[msgIdx].blocks[blockIdx].toolCall?.input[ToolCall.detectedFileChangesInputKey] = input
                }
                break
            }
        }
        recordThreadFileEdits(sessionId: resolvedKey, paths: batch.savedPaths)
        broadcastMobileFileEditsChanged(sessionID: resolvedKey, savedCount: batch.fileCount)
    }

    /// Drains any in-flight shell/structured edit detection tasks for `sessionKey`
    /// so `CodeReviewHook` and `saveSession` observe every detected file edit.
    func awaitPendingShellDetections(for sessionKey: String) async {
        while true {
            let resolvedKey = resolveCurrentSessionId(sessionKey)
            let batch = Array((pendingShellDetectionTasks[resolvedKey] ?? [:]).values)
            guard !batch.isEmpty else { break }
            for task in batch {
                _ = await task.value
            }
        }
    }

    /// Rehydrates persisted `DetectedShellFileChange` metadata onto `ToolCall`s
    /// when loading sessions from disk.
    func rehydrateDetectedToolChanges(
        in messages: [ChatMessage],
        sessionId: String
    ) -> [ChatMessage] {
        guard !messages.isEmpty else { return messages }
        let previous = threadStore.legacyShellEditFilters[sessionId]?.batches.mapValues(\.date)
        let byToolId = threadStore.loadDetectedToolChanges(sessionId: sessionId, messages: messages)
        if previous != threadStore.legacyShellEditFilters[sessionId]?.batches.mapValues(\.date) {
            threadFileEditsRevision &+= 1
            if threadStore.legacyShellEditFilters[sessionId] != nil {
                Task { [weak self, threadStore] in
                    guard let paths = await threadStore.resolveLegacyEditPaths(sessionId: sessionId),
                          let self, self.threadStore === threadStore else { return }
                    if paths.isEmpty {
                        self.removeThreadFileEditsFromIndex([sessionId])
                    } else {
                        let previewable = paths.contains { !PlanLogic.isPlanFilePath($0) }
                        self.threadFileEditPresence[sessionId] = previewable ? .previewable : .planOnly
                    }
                }
            }
        }
        guard !byToolId.isEmpty else { return messages }

        return messages.map { message in
            guard message.role == .assistant else { return message }
            var mutated = false
            let updatedBlocks: [MessageBlock] = message.blocks.map { block in
                guard var call = block.toolCall, let changes = byToolId[call.id] else {
                    return block
                }
                mutated = true
                call.setDetectedShellFileChanges(changes)
                return .toolCall(call)
            }
            guard mutated else { return message }
            var copy = message
            copy.blocks = updatedBlocks
            return copy
        }
    }

    // MARK: - Task Tracking Helpers

    private func registerPendingShellDetectionTask(
        _ task: Task<Void, Never>,
        id: UUID,
        sessionKey: String
    ) {
        let resolvedKey = resolveCurrentSessionId(sessionKey)
        pendingShellDetectionTasks[resolvedKey, default: [:]][id] = task
    }

    private func removePendingShellDetectionTask(id: UUID, initialSessionKey: String) {
        let resolvedKey = resolveCurrentSessionId(initialSessionKey)
        pendingShellDetectionTasks[resolvedKey]?.removeValue(forKey: id)
        if pendingShellDetectionTasks[resolvedKey]?.isEmpty == true {
            pendingShellDetectionTasks.removeValue(forKey: resolvedKey)
        }
        if resolvedKey != initialSessionKey {
            pendingShellDetectionTasks[initialSessionKey]?.removeValue(forKey: id)
            if pendingShellDetectionTasks[initialSessionKey]?.isEmpty == true {
                pendingShellDetectionTasks.removeValue(forKey: initialSessionKey)
            }
        }
    }
}
