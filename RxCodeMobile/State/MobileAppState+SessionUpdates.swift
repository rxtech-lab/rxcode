import Foundation
import RxCodeCore
import RxCodeSync
import SwiftUI
import os.log

extension MobileAppState {
    func applyRunProfileResult(_ result: RunProfileResultPayload) {
        inFlightRunProfileRequests.remove(result.clientRequestID)
        if let profiles = result.profiles {
            runProfilesByProject[result.projectID] = profiles
            logger.info("[RunProfiles] applied result profiles project=\(result.projectID.uuidString, privacy: .public) count=\(profiles.count, privacy: .public)")
        }
        if let task = result.task {
            upsertRunTask(task)
        }
        if result.ok {
            lastRunProfileError = nil
            Task { await self.requestSnapshot() }
        } else {
            lastRunProfileError = result.errorMessage ?? String(localized: "Run profile operation failed.")
        }
    }

    func applyRunnableDetectResult(_ result: RunnableDetectResultPayload) {
        runnableDetectInFlight.remove(result.projectID)
        if pendingRunnableDetectRequestID == result.clientRequestID {
            pendingRunnableDetectRequestID = nil
        }
        if result.ok, let detected = result.detected {
            detectedRunnablesByProject[result.projectID] = detected
            runnableDetectError = nil
            logger.info("[RunProfiles] applied detection project=\(result.projectID.uuidString, privacy: .public) xcode=\(detected.xcode.count, privacy: .public) npm=\(detected.npm.count, privacy: .public) make=\(detected.make.count, privacy: .public)")
        } else {
            runnableDetectError = result.errorMessage ?? String(localized: "Failed to detect runnables.")
        }
    }

    func applySkillCatalogResult(_ result: SkillCatalogResultPayload) {
        guard pendingSkillCatalogRequestID == result.clientRequestID else { return }
        pendingSkillCatalogRequestID = nil
        skillCatalogLoading = false
        if result.ok {
            skillCatalog = result.plugins
            skillSources = result.sources
            skillCatalogError = nil
        } else {
            skillCatalogError = result.errorMessage ?? String(localized: "Failed to load skills.")
        }
    }

    func applySkillMutationResult(_ result: SkillMutationResultPayload) {
        inFlightSkillMutations.remove(result.pluginID)
        skillCatalog = result.plugins
        skillSources = result.sources
        if result.ok {
            lastSkillError = nil
        } else {
            lastSkillError = result.errorMessage ?? String(localized: "Skill operation failed.")
        }
    }

    func applySkillSourceMutationResult(_ result: SkillSourceMutationResultPayload) {
        if let key = skillSourceMutationKeys.removeValue(forKey: result.clientRequestID) {
            inFlightSkillSourceMutations.remove(key)
        }
        if let sourceID = result.sourceID {
            inFlightSkillSourceMutations.remove(sourceID)
        }
        skillCatalog = result.plugins
        skillSources = result.sources
        if result.ok {
            lastSkillError = nil
        } else {
            lastSkillError = result.errorMessage ?? String(localized: "Skill source operation failed.")
        }
    }

    func applyACPRegistryResult(_ result: ACPRegistryResultPayload) {
        guard pendingACPRegistryRequestID == result.clientRequestID else { return }
        pendingACPRegistryRequestID = nil
        acpRegistryLoading = false
        if result.ok {
            acpRegistryAgents = result.registryAgents
            acpInstalledClients = result.installedClients
            acpRegistryError = nil
        } else {
            acpRegistryError = result.errorMessage ?? String(localized: "Failed to load the agent registry.")
        }
    }

    func applyACPMutationResult(_ result: ACPMutationResultPayload) {
        if let key = acpMutationKeys.removeValue(forKey: result.clientRequestID) {
            inFlightACPMutations.remove(key)
        }
        acpRegistryAgents = result.registryAgents
        acpInstalledClients = result.installedClients
        if result.ok {
            lastACPError = nil
        } else {
            lastACPError = result.errorMessage ?? String(localized: "Agent operation failed.")
        }
    }

    func applyMCPConfigResult(_ result: MCPConfigResultPayload) {
        guard pendingMCPConfigRequestID == result.clientRequestID else { return }
        pendingMCPConfigRequestID = nil
        mcpConfigLoading = false
        if result.ok {
            mcpServers = result.servers
            mcpConfigError = nil
        } else {
            mcpConfigError = result.errorMessage ?? String(localized: "Failed to load MCP servers.")
        }
    }

    func applyMCPMutationResult(_ result: MCPMutationResultPayload) {
        inFlightMCPMutations.remove(result.serverName)
        mcpServers = result.servers
        if result.ok {
            lastMCPError = nil
        } else {
            lastMCPError = result.errorMessage ?? String(localized: "MCP operation failed.")
        }
    }

    func upsertRunTask(_ task: MobileRunTaskSnapshot) {
        if let idx = runTasks.firstIndex(where: { $0.taskId == task.taskId }) {
            runTasks[idx] = task
        } else {
            runTasks.insert(task, at: 0)
        }
        runTasks.sort { $0.startedAt > $1.startedAt }
    }

    @discardableResult
    func applySessionUpdate(_ update: SessionUpdatePayload) -> SyncTraffic.Outcome {
        if let previous = update.previousSessionID, previous != update.sessionID {
            sessionIDRedirects[previous] = update.sessionID
            for (stale, target) in sessionIDRedirects where target == previous {
                sessionIDRedirects[stale] = update.sessionID
            }
            if let carried = messagesBySession.removeValue(forKey: previous) {
                if let existing = messagesBySession[update.sessionID], !existing.isEmpty {
                    // The new session id already accumulated live messages
                    // before the redirect landed. Prepend the carried history,
                    // deduped by id, so the older messages aren't dropped.
                    let existingIDs = Set(existing.map(\.id))
                    messagesBySession[update.sessionID] =
                        carried.filter { !existingIDs.contains($0.id) } + existing
                } else {
                    messagesBySession[update.sessionID] = carried
                }
            }
            if sessionsWithMoreMessages.remove(previous) != nil {
                sessionsWithMoreMessages.insert(update.sessionID)
            }
            agentRelayHistory.removeValue(forKey: previous)
            loadingMoreSessions.remove(previous)
            pendingLoadMoreRequests = pendingLoadMoreRequests.filter { $0.value.sessionID != previous }
            if restoredThreadHistories.remove(previous) != nil {
                restoredThreadHistories.insert(update.sessionID)
                if let anchor = threadHistoryAnchors.removeValue(forKey: previous) {
                    threadHistoryAnchors[update.sessionID] = anchor
                }
                dirtyThreadHistories.remove(previous)
                saveThreadHistory(session: update.sessionID)
                agentHistoryCache.remove(peer: pairedDesktopPubkey, session: previous)
            }
            if pendingThreadMessageRequest?.sessionID == previous {
                pendingThreadMessageRequest?.sessionID = update.sessionID
            }
            if activeSessionID == previous {
                activeSessionID = update.sessionID
            }
            sessions.removeAll { $0.id == previous }
        }

        // Most tokens replace the tail. Reuse the lookup for relay revision
        // checks and avoid holding a second copy of the transcript on write.
        let messageIndex = update.message.flatMap { message in
            messagesBySession[update.sessionID]?.lastIndex { $0.id == message.id }
        }
        if let revision = update.agentRelayRevision {
            var history = agentRelayHistory[update.sessionID] ?? MobileAgentRelayHistory()
            if let message = update.message {
                let hasMessage = messageIndex != nil
                guard history.accepts(revision, for: message.id, replacing: hasMessage) else { return .stale }
                if hasMessage || update.kind == .messageAppended {
                    history.messageRevisions[message.id] = revision
                }
            }
            if update.isStreaming != nil { _ = history.acceptStreamingRevision(revision) }
            agentRelayHistory[update.sessionID] = history
        }

        if let summary = update.summary {
            upsertSessionSummary(summary)
        } else if let isStreaming = update.isStreaming {
            updateSessionStreamingFlag(sessionID: update.sessionID, isStreaming: isStreaming)
        }

        if let isThinking = update.isThinking {
            setSessionThinking(sessionID: update.sessionID, isThinking: isThinking)
        }
        // A session that is no longer streaming cannot still be thinking.
        if update.isStreaming == false {
            setSessionThinking(sessionID: update.sessionID, isThinking: false)
        }

        if update.fileEditsChanged == true, threadChanges?.sessionID == update.sessionID {
            threadChanges = nil
            if visibleChangesSession == update.sessionID {
                Task { [weak self] in await self?.requestThreadChanges(sessionID: update.sessionID) }
            }
        }

        switch update.kind {
        case .messageAppended:
            if let m = update.message {
                // A subscription snapshot can already contain this live append.
                if messageIndex != nil { return .duplicateMessage }
                if restoredThreadHistories.contains(update.sessionID), messagesBySession[update.sessionID] == nil {
                    threadHistoryAnchors[update.sessionID] = m.id
                }
                messagesBySession[update.sessionID, default: []].append(m)
                if !m.isStreaming { reactToMessage(m, session: update.sessionID) }
                saveThreadHistoryAfterMessageUpdate(session: update.sessionID, isStreaming: m.isStreaming)
            }
        case .messageUpdated:
            if var m = update.message, let idx = messageIndex,
               let previous = messagesBySession[update.sessionID]?[idx] {
                m.mergeAgentBubbleDeletions(previous.deletedAgentBubbles)
                guard previous != m else { return .duplicateMessage }
                if previous.isStreaming && !m.isStreaming { reactToMessage(m, session: update.sessionID) }
                messagesBySession[update.sessionID]?[idx] = m
                saveThreadHistoryAfterMessageUpdate(session: update.sessionID, isStreaming: m.isStreaming)
            } else if update.message != nil {
                return .missingMessage
            }
        case .streamingFinished:
            if dirtyThreadHistories.contains(update.sessionID) {
                saveThreadHistory(session: update.sessionID)
            }
            setSessionThinking(sessionID: update.sessionID, isThinking: false)
            // Soft success cue, but only when the user is actually looking at
            // (or last looked at) the session that just finished. Avoids
            // buzzing on background-session completions.
            if update.sessionID == activeSessionID {
                MobileHaptics.streamFinished()
            }
        case .streamingStarted, .statusChanged:
            // Surface as a flag on the relevant session row.
            break
        }
        return .ok
    }

    func upsertSessionSummary(_ summary: SessionSummary) {
        var updated = sessions
        if let index = updated.firstIndex(where: { $0.id == summary.id }) {
            guard updated[index] != summary else { return }
            updated[index] = summary
        } else {
            updated.append(summary)
        }
        updated.sort { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
        sessions = updated
    }

    func updateSessionStreamingFlag(sessionID: String, isStreaming: Bool) {
        // Each token carries the session flag. Only find the row on a transition.
        guard sessionListIndex.streamingSessionIDs.contains(sessionID) != isStreaming else { return }
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let current = sessions[index]
        sessions[index] = SessionSummary(
            id: current.id,
            projectId: current.projectId,
            title: current.title,
            updatedAt: current.updatedAt,
            isPinned: current.isPinned,
            isArchived: current.isArchived,
            isStreaming: isStreaming,
            computerUseStreamID: isStreaming ? current.computerUseStreamID : nil,
            attention: current.attention,
            progress: current.progress,
            todos: current.todos,
            queuedMessages: current.queuedMessages,
            hasUncheckedCompletion: current.hasUncheckedCompletion,
            isInterrupted: current.isInterrupted && !isStreaming,
            parentThreadId: current.parentThreadId,
            threadLabel: current.threadLabel,
            changedFileCount: current.changedFileCount,
            queuedSendMode: current.queuedSendMode,
            voiceProvider: current.voiceProvider, agentProfileID: current.agentProfileID,
            voiceWorkspaceID: current.voiceWorkspaceID, chatModel: current.chatModel, pullRequestURL: current.pullRequestURL
        )
    }

    func setSessionThinking(sessionID: String, isThinking: Bool) {
        guard thinkingSessions.contains(sessionID) != isThinking else { return }
        if isThinking {
            thinkingSessions.insert(sessionID)
        } else {
            thinkingSessions.remove(sessionID)
        }
    }
}
