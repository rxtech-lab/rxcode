import Foundation
import os
import RxCodeCore

extension AppState {
    func isThreadInterrupted(_ summary: ChatSession.Summary) -> Bool {
        if summary.threadLabel == ChatSession.codingPlanLabel, let id = UUID(uuidString: summary.id),
           let status = codingPlanRooms[id]?.plan.planningStatus ?? briefingPlans.first(where: { $0.id == id })?.planningStatus {
            return status == "interrupted"
        }
        return summary.hasUnfinishedTurn == true && sessionActivity[summary.id]?.isStreaming != true
    }

    /// The thread row and its checkpoint move together when a provider assigns its native ID.
    func beginTurnRecovery(sessionID: String, streamID: UUID) async {
        sessionStates[sessionID]?.checkoutLookupStreamID = nil
        sessionStates[sessionID]?.todoContinuationSource = nil
        guard let index = allSessionSummaries.firstIndex(where: { $0.id == sessionID }) else { return }
        var source = allSessionSummaries[index]
        if source.hasUnfinishedTurn == true,
           let prior = TurnCheckpoint.reference(in: threadStore.fetch(id: sessionID)?.readableUnfinishedTranscript),
           prior.prefixCount > 0 {
            // The previous run may have been promoted before its first full save.
            source.id = prior.sessionID
            source.origin = prior.origin
            if source.id != sessionID { sessionStates[sessionID]?.supersededTranscriptIDs.insert(source.id) }
        }
        if allSessionSummaries[index].hasUnfinishedTurn == true,
           allSessionSummaries[index].origin == .cliBacked {
            // A recovered Claude turn can contain output the CLI never committed to JSONL.
            allSessionSummaries[index].origin = .legacyRxCode
            threadStore.upsert(allSessionSummaries[index])
        }
        sessionStates[sessionID]?.latestTurnID = streamID
        sessionStates[sessionID]?.checkpointWriter = nil
        sessionStates[sessionID]?.checkpointRegistered = false
        setTurnUnfinished(true, sessionID: sessionID)
        let writer = await TurnCheckpoint.prepare(
            summary: source, messages: sessionStates[sessionID]?.messages ?? [],
            cwd: source.worktreePath ?? sessionProject(id: source.projectId)?.path ?? "",
            persistence: persistence, root: threadStore.storageRootURL
        )
        guard sessionStates[sessionID]?.activeStreamId == streamID else { return }
        sessionStates[sessionID]?.checkpointWriter = writer
        await checkpointTurn(sessionID: sessionID, streamID: streamID)
    }

    /// Coalesce events independently of the visible window's text flush timer.
    func scheduleTurnCheckpoint(sessionID: String, streamID: UUID) {
        guard let state = sessionStates[sessionID], state.activeStreamId == streamID,
              state.checkpointTask == nil else { return }
        sessionStates[sessionID]?.checkpointTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self else { return }
            let key = resolveCurrentSessionId(sessionID)
            guard sessionStates[key]?.activeStreamId == streamID else { return }
            sessionStates[key]?.checkpointTask = nil
            await checkpointTurn(sessionID: key, streamID: streamID)
        }
    }

    func checkpointTurn(sessionID: String, streamID: UUID) async {
        guard sessionStates[sessionID]?.activeStreamId == streamID else { return }
        flushPendingUpdates(for: sessionID, forceText: true)
        sessionStates[sessionID]?.checkpointRevision += 1
        guard let snapshot = sessionStates[sessionID], let writer = snapshot.checkpointWriter else { return }
        do {
            try await writer.append(snapshot.messages, revision: snapshot.checkpointRevision)
            guard !snapshot.checkpointRegistered else { return }
            let key = resolveCurrentSessionId(sessionID)
            guard let current = sessionStates[key], current.activeStreamId == streamID,
                  current.checkpointRevision == snapshot.checkpointRevision else { return }
            if try threadStore.saveUnfinishedTranscript(writer.checkpoint.reference(), sessionID: key) {
                sessionStates[key]?.checkpointRegistered = true
            }
        } catch {
            logger.error("Failed to checkpoint thread \(sessionID): \(error.localizedDescription)")
        }
    }

    func checkpointActiveTurns() async {
        for (key, state) in sessionStates where state.isStreaming {
            if let id = state.activeStreamId {
                await checkpointTurn(sessionID: resolveCurrentSessionId(key), streamID: id)
            }
        }
    }

    func interruptStream(sessionID: String, streamID: UUID, projectID: UUID, message: String) async {
        guard sessionStates[sessionID]?.activeStreamId == streamID else { return }
        flushPendingUpdates(for: sessionID, forceText: true)
        updateState(sessionID) { $0.messages.append(ChatMessage(role: .assistant, content: message, isError: true)) }
        await checkpointTurn(sessionID: sessionID, streamID: streamID)
        guard sessionStates[sessionID]?.activeStreamId == streamID else { return }
        finalizeStreamSession(for: sessionID, interrupted: true)
        recordStreamCompletion(streamId: streamID, sessionId: sessionID,
                               assistantText: lastAssistantResponseText(in: stateForSession(sessionID).messages), error: message)
        await awaitPendingShellDetections(for: sessionID)
        await saveSession(sessionId: sessionID, projectId: projectID, messages: stateForSession(sessionID).messages)
    }

    func setTurnUnfinished(_ unfinished: Bool, sessionID: String) {
        guard let index = allSessionSummaries.firstIndex(where: { $0.id == sessionID }) else { return }
        allSessionSummaries[index].hasUnfinishedTurn = unfinished
        threadStore.setTurnOutcome(sessionID: sessionID, unfinished: unfinished)
    }

    /// Publish the outcome immediately. The final transcript save commits it to disk.
    func settleTurn(sessionID: String, interrupted: Bool, preservePartialTranscript: Bool = false) {
        sessionStates[sessionID]?.checkpointTask?.cancel()
        sessionStates[sessionID]?.checkpointTask = nil
        sessionStates[sessionID]?.checkpointWriter = nil
        guard let index = allSessionSummaries.firstIndex(where: { $0.id == sessionID }) else { return }
        allSessionSummaries[index].hasUnfinishedTurn = interrupted
        if (interrupted || preservePartialTranscript), allSessionSummaries[index].origin == .cliBacked {
            allSessionSummaries[index].origin = .legacyRxCode
        }
    }

    func restoreLegacyTurnOutcome(_ messages: [ChatMessage], sessionID: String) {
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }),
              summary.hasUnfinishedTurn == nil, sessionActivity[sessionID]?.isStreaming != true,
              let last = messages.last else { return }
        setTurnUnfinished(last.isError || last.isStreaming || last.role == .user, sessionID: sessionID)
    }

    func loadLegacyTurnOutcome(for summary: ChatSession.Summary) async {
        guard summary.hasUnfinishedTurn == nil, let project = sessionProject(id: summary.projectId),
              let full = await persistence.loadFullSession(summary: summary, cwd: summary.worktreePath ?? project.path),
              !Task.isCancelled else { return }
        restoreLegacyTurnOutcome(full.messages, sessionID: summary.id)
    }

    @discardableResult
    func resumeInterruptedTurn(in window: WindowState) async -> UUID? {
        guard let key = window.currentSessionId,
              let summary = allSessionSummaries.first(where: { $0.id == key }), summary.hasUnfinishedTurn == true,
              let state = sessionStates[key], !state.isStreaming, !state.isLoadingFromDisk,
              let lastUserIndex = state.messages.lastIndex(where: { $0.role == .user }) else { return nil }

        var prompt = "Continue the interrupted task from where you stopped."
        let provider = state.agentProvider ?? summary.agentProvider
        let turn = state.messages[lastUserIndex...]
        let restart = provider == .codex && Self.rejectedCodexRecovery(turn)
        if provider != .flowcy && (restart || resumeSessionId(for: provider, threadId: key) == nil || provider == .acp || provider == .localAgent) {
            prompt += "\n\nInterrupted turn:\n" + Self.interruptedTurnContext(turn)
        }
        return await sendPrompt(prompt, skipAppendingUserMessage: true, forceFreshSession: restart, in: window)
    }

    // Codex can issue a thread ID before rejecting turn/start. Such a thread has
    // no persisted rollout. Older SDK failures surfaced only the MCP stderr.
    private static func rejectedCodexRecovery(_ turn: ArraySlice<ChatMessage>) -> Bool {
        guard let last = turn.last, last.isError else { return false }
        let error = last.content
        if error.contains("no rollout found for thread id") { return true }
        guard error.hasPrefix("Agent process exited with code -1."), error.contains("rmcp::transport::worker") else {
            return false
        }
        var size = 0
        for message in turn where !message.isError {
            for block in message.blocks {
                size += block.toolCall?.result?.unicodeScalars.count ?? 0
                if size > 1_048_576 { return true }
            }
        }
        return false
    }

    /// Keep the request intact. Bound replayed output separately so a single
    /// large tool result cannot crowd out the latest progress or block resume.
    static func interruptedTurnContext(_ turn: ArraySlice<ChatMessage>) -> String {
        guard let request = turn.first else { return "" }
        let original = ([request.role.rawValue, request.content] + request.attachmentPaths.map(\.path))
            .joined(separator: "\n")
        var remaining = 96_000
        var recent: [String] = []
        for message in turn.dropFirst().reversed() where !message.isError {
            var lines: [String] = []
            func append(_ value: String, limit: Int) {
                guard remaining > 0 else { return }
                let line = recoveryExcerpt(value, limit: min(remaining, limit))
                remaining -= line.unicodeScalars.count + 1
                lines.append(line)
            }

            for path in message.attachmentPaths.reversed() { append(path.path, limit: 4096) }
            for block in message.blocks.reversed() {
                guard remaining > 0 else { break }
                if let text = block.text {
                    append(text, limit: 16_384)
                } else if let call = block.toolCall {
                    let result = recoveryExcerpt(call.result ?? "unfinished", limit: 4096)
                    append("\(call.name): \(result)", limit: 4608)
                }
            }
            recent.append(([message.role.rawValue] + lines.reversed()).joined(separator: "\n"))
            remaining -= message.role.rawValue.utf8.count + 2
            if remaining <= 0 {
                recent.append("[Earlier progress omitted]")
                break
            }
        }
        return ([original] + recent.reversed()).joined(separator: "\n\n")
    }

    private static func recoveryExcerpt(_ value: String, limit: Int) -> String {
        let scalars = value.unicodeScalars
        guard scalars.dropFirst(limit).isEmpty == false else { return value }
        let half = limit / 2
        return String(scalars.prefix(half)) + "\n[Output shortened]\n" + String(scalars.suffix(half))
    }
}
