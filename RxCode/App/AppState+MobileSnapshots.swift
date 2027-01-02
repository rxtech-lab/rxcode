import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

// MARK: - Mobile Snapshot Broadcasting

extension AppState {
    func nextMobileSnapshotSeq() -> UInt64 {
        mobileSnapshotSeq &+= 1
        if mobileSnapshotSeq == 0 { mobileSnapshotSeq = 1 } // skip wraparound zero
        return mobileSnapshotSeq
    }

    /// Runs one broadcast at a time. Changes that arrive during a broadcast share
    /// the next one, so a burst cannot stack up snapshots and their git calls.
    func scheduleMobileSnapshotBroadcast() {
        mobileSnapshotBroadcastPending = true
        guard mobileSnapshotBroadcastTask == nil else { return }
        mobileSnapshotBroadcastTask = Task { @MainActor [weak self] in
            while self?.mobileSnapshotBroadcastPending == true {
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.mobileSnapshotBroadcastPending = false
                await self?.broadcastMobileSnapshots()
            }
            self?.mobileSnapshotBroadcastTask = nil
        }
    }

    func broadcastMobileSnapshots() async {
        // Skip peers the relay has already told us are offline — sending to
        // them costs a round-trip just to get back `delivery_failed`, and on
        // remote relays that RTT (200ms+) adds up fast across 5+ peers.
        // Presence flips back to `.online` the moment any inbound payload
        // arrives, so a peer that comes back gets snapshots again
        // immediately.
        let targets = MobileSyncService.shared.pairedDevices
            .filter { $0.onlineState != .offline }
            .map(\.pubkeyHex)
        guard !targets.isEmpty else { return }
        for hex in targets {
            await sendMobileSnapshot(toHex: hex, activeSessionID: nil, stage: .prepareBroadcast)
        }
    }

    var mobileBriefingRevision: String {
        let scope = projects.map(\.id).hashValue
        return "\(mobileBriefingEpoch)-\(scope)-\(branchBriefingRevision)-\(threadSummaryRevision)"
    }

    func currentMobileBriefings() -> BriefingHistory {
        let revision = mobileBriefingRevision
        if let cached = mobileBriefingCache, cached.revision == revision { return cached }
        let history = BriefingHistory(revision: revision, threads: mobileThreadSummaries(), branches: mobileBranchBriefings())
        mobileBriefingCache = history
        return history
    }

    /// Opening a thread must not wait for Git, model catalogs or the agent hub.
    func sendMobileHistory(toHex hex: String, sessionID: String, cached: [String: String]? = nil) async {
        let revision = agentRelaySessionID(for: sessionID).map { _ in agentRelayRevision }
        let active = await mobileActiveSessionPayload(for: sessionID)
        guard let id = active.id, !Task.isCancelled, MobileSyncService.shared.isPairedPeer(hex) else { return }
        if active.messages != nil { markCompletionRead(for: id) }
        rememberMobileThread(id, peer: hex)
        let deletions = threadStore.fetch(id: id)?.agentMessageDeletionsData.map(ThreadStore.decodeAgentMessageDeletions)
        let summary = mobileSessionSummary(for: id)
        let page = await ThreadHistoryPage.transfer(active.messages ?? [], cached: cached)
        let history = SnapshotPayload(
            projects: [], sessions: summary.map { [$0] } ?? [], activeSessionID: id,
            activeSessionMessages: active.messages == nil ? nil : page.messages, activeSessionHasMore: active.hasMore,
            seq: nextMobileSnapshotSeq(), agentRelayRevision: revision,
            activeSessionAgentMessageDeletions: deletions, historyOnly: true, historyOrder: page.order
        )
        if let fit = try? await history.fittingWithSize() {
            await MobileSyncService.shared.send(.snapshot(fit.snapshot), toHex: hex, budgetBytes: fit.budgetBytes)
        } else {
            // Acknowledge the request without sending an oversized frame or clearing cached messages.
            let missing = SnapshotPayload(projects: [], sessions: [], activeSessionID: id,
                                          seq: history.seq, historyOnly: true)
            await MobileSyncService.shared.send(.snapshot(missing), toHex: hex)
        }
    }

    private func rememberMobileThread(_ id: String, peer: String) {
        var opened = mobileOpenedThreads[peer, default: []]
        opened.removeAll { $0 == id }
        mobileOpenedThreads[peer] = opened.suffix(19) + [id]
    }

    func sendMobileSnapshot(toHex hex: String, activeSessionID: String?, stage: SyncTraffic.Stage = .prepareAction) async {
        let sync = MobileSyncService.shared
        if stage == .prepareBroadcast, sync.deferWorkspaceIfReading(hex) { return }
        // Sending or resuming in an existing chat already emits the message
        // and status over its live subscription. New threads still need their ID.
        if stage == .prepareAction, let activeSessionID, sync.readingPeers.contains(hex),
           sync.subscribedSessions[hex] == activeSessionID { return }

        // Startup, path promotion and foreground recovery can all request the
        // same directory before the first Git sweep has completed.
        let directoryOnly = stage == .prepareRequested && activeSessionID == nil && sync.compactPeers.contains(hex)
        if directoryOnly, !sync.preparingRequestedWorkspaces.insert(hex).inserted { return }
        defer { if directoryOnly { sync.preparingRequestedWorkspaces.remove(hex) } }
        let start = ContinuousClock.now
        // A mobile picker uses this same Mac catalog. Keep the snapshot responsive
        // while expired providers load. The observer pushes any changed results.
        refreshLocalModelCatalogs()
        await sendAgentHub(to: hex, broadcast: stage == .prepareBroadcast)
        // Populate the OpenAI summarization model list so mobile's model
        // picker has options. Fetched at most once — a prior failure (no API
        // key, bad endpoint) is recorded in `openAISummarizationModelsError`
        // and not retried on every snapshot.
        if summarizationProvider == .openAI,
           openAISummarizationModels.isEmpty,
           openAISummarizationModelsError == nil,
           !isLoadingOpenAISummarizationModels {
            await refreshOpenAISummarizationModels()
        }
        let agentRelayFloor = activeSessionID.flatMap(agentRelaySessionID(for:)).map { _ in agentRelayRevision }
        let active = await mobileActiveSessionPayload(for: activeSessionID)
        // Viewing a thread on any paired device counts as reading it: drop the
        // "finished, unread" flag so the green indicator clears on desktop and
        // mobile alike. Done before the snapshot is built so the payload below
        // already reflects the cleared state.
        if let activeID = active.id, active.messages != nil { markCompletionRead(for: activeID) }
        let branches = await mobileProjectBranches()
        // Warm the shared provider readings for mobile. Subsequent snapshots
        // reuse them, and observeMobileSnapshotInputs broadcasts fresh readings.
        Task { [weak self] in
            await self?.refreshRateLimitUsage()
            await self?.refreshCodexRateLimitUsage()
        }
        let hostMetrics = await SystemMetricsService.shared.sample()
        let runProfiles = await mobileRunProfiles()
        let runTasks = mobileRunTaskSnapshots()
        let webProxy = await localWebProxy.proxyInfo()
        let documentBriefings = await briefingStore.list()
            .filter(\.isPublished)
            .map { MobileBriefingDocument(
                id: $0.id, title: $0.title, format: $0.format.rawValue,
                projectId: $0.projectId, createdAt: $0.createdAt, updatedAt: $0.updatedAt
            ) }
        if let webProxy {
            logger.info("[WebBrowserSync] snapshot includes web proxy host=\(webProxy.host, privacy: .public) port=\(webProxy.port, privacy: .public) to mobileKey=\(String(hex.prefix(12)), privacy: .public)")
        } else {
            logger.warning("[WebBrowserSync] snapshot has no web proxy info to mobileKey=\(String(hex.prefix(12)), privacy: .public)")
        }
        let sessions = await mobileSessionSummaries()
        guard !Task.isCancelled else { return }
        if stage == .prepareBroadcast, sync.deferWorkspaceIfReading(hex) { return }
        let knownProjectIDs = Set(projects.map(\.id))
        let deletions = active.id.flatMap { threadStore.fetch(id: $0)?.agentMessageDeletionsData }
            .map(ThreadStore.decodeAgentMessageDeletions)
        let compact = MobileSyncService.shared.compactPeers.contains(hex)
        let briefings = currentMobileBriefings()
        let fullPayload = SnapshotPayload(
            projects: projects,
            sessions: sessions,
            branchBriefings: compact ? nil : briefings.branches,
            briefingPlans: briefingPlans.filter { knownProjectIDs.contains($0.projectID) },
            briefingDocuments: documentBriefings,
            usageDashboard: usageDashboard,
            threadSummaries: briefings.threads,
            ciStatuses: mobileCIStatuses(),
            settings: mobileSettingsSnapshot(),
            activeSessionID: active.id,
            activeSessionMessages: active.messages,
            activeSessionHasMore: active.hasMore,
            projectBranches: branches,
            usage: MobileUsageSnapshot(
                claudeCode: latestRateLimitUsage,
                codex: latestCodexRateLimitUsage
            ),
            hostMetrics: hostMetrics,
            runProfiles: runProfiles,
            runTasks: runTasks,
            webProxy: webProxy,
            seq: nextMobileSnapshotSeq(),
            voiceCalls: MobileSyncService.shared.voiceCalls.capabilities,
            agentRelayRevision: agentRelayFloor,
            activeSessionAgentMessageDeletions: deletions,
            briefingRevision: compact ? briefings.revision : nil
        )
        if let activeID = active.id { rememberMobileThread(activeID, peer: hex) }
        let pagesThreads = MobileSyncService.shared.pairedDevices.first { $0.pubkeyHex == hex }?.pagesThreads == true
        let payload = compact || pagesThreads
            ? fullPayload.pagingThreads(opened: Set(mobileOpenedThreads[hex] ?? []))
            : fullPayload
        // The relay closes the socket on an oversized message. The phone then
        // reconnects and asks again, so sending one repeats this work forever.
        let fit: (snapshot: SnapshotPayload, budgetBytes: Int)?
        do {
            fit = try await payload.fittingWithSize()
        } catch {
            fit = nil
            logger.error("[MobileSync] could not encode snapshot: \(error.localizedDescription, privacy: .public)")
        }
        SyncTraffic.shared.record(.snapshot(payload), stage: stage, path: sync.syncPath(for: hex),
                                  since: start, outcome: fit == nil ? .failed : .ok)
        if stage == .prepareBroadcast, sync.deferWorkspaceIfReading(hex) { return }
        if let (fitted, bytes) = fit {
            if fitted.sessions.count < payload.sessions.count {
                logger.info("[MobileSync] left \(payload.sessions.count - fitted.sessions.count, privacy: .public) older archived sessions out of the snapshot to fit the relay limit")
            }
            await sync.send(.snapshot(fitted), toHex: hex, budgetBytes: bytes)
        } else {
            logger.error("[MobileSync] snapshot not sent: it does not fit the relay limit without archived sessions")
        }
        // The snapshot doesn't carry the question queue; send it alongside so a
        // freshly connected device renders any outstanding question banner.
        await MobileSyncService.shared.send(
            .questionQueue(QuestionQueuePayload(questions: mobilePendingQuestionPayloads())),
            toHex: hex
        )
        guard !mobileSyncObservers.isEmpty else { return }
        await MobileSyncService.shared.send(
            .confirmationQueue(mobileConfirmationQueuePayload()),
            toHex: hex
        )
        logger.info(
            "[MobileSync] sent snapshot projects=\(self.projects.count, privacy: .public) sessions=\(payload.sessions.count, privacy: .public) runProfileProjects=\(runProfiles.count, privacy: .public) runProfileTotal=\(runProfiles.reduce(0) { $0 + $1.profiles.count }, privacy: .public) runTasks=\(runTasks.count, privacy: .public) active=\(active.id ?? "<nil>", privacy: .public) to mobileKey=\(String(hex.prefix(12)), privacy: .public)"
        )
    }

    /// One page of a project's thread history for a phone that scrolled past the
    /// threads in its snapshot.
    func mobileThreadPage(_ request: ThreadPageRequest) async -> ThreadPageResult {
        let page = ThreadPaging.page(of: allSessionSummaries, for: request)
        return ThreadPageResult(
            sessions: await mobileSessionSummaries(for: page.items),
            cursor: page.cursor, remainingCount: page.remainingCount
        )
    }

    func mobileSessionSummaries() async -> [RxCodeSync.SessionSummary] {
        // Agent conversations and subagent threads show in the phone's Chat tab.
        let knownProjectIds = Set(sessionProjects.map(\.id))
        return await mobileSessionSummaries(for: allSessionSummaries
            .filter { knownProjectIds.contains($0.projectId) }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
                return lhs.updatedAt > rhs.updatedAt
            })
    }

    private func mobileSessionSummaries(for summaries: [ChatSession.Summary]) async -> [RxCodeSync.SessionSummary] {
        let persisted = await threadStoreReader.loadMobileSessionData(excluding: threadStore.legacyShellEditFilters)
        return summaries.map { summary in
            mobileSessionSummary(
                from: summary,
                todos: mobileTodoItems(forSessionId: summary.id, recorded: persisted.todos[summary.id]),
                queued: persisted.queues[summary.id] ?? [],
                changedFileCount: persisted.fileEditCounts[summary.id] ?? 0
            )
        }
    }

    func mobileSessionSummary(for sessionID: String, savedCount: Int? = nil) -> RxCodeSync.SessionSummary? {
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }) else {
            return nil
        }
        return mobileSessionSummary(from: summary, savedCount: savedCount)
    }

    func mobileSessionSummary(from summary: ChatSession.Summary, savedCount: Int? = nil) -> RxCodeSync.SessionSummary {
        mobileSessionSummary(
            from: summary,
            todos: mobileTodoItems(forSessionId: summary.id),
            queued: threadStore.loadQueue(sessionKey: summary.id),
            changedFileCount: threadStore.visibleFileEditCount(sessionId: summary.id, savedCount: savedCount)
        )
    }

    private func mobileSessionSummary(
        from summary: ChatSession.Summary,
        todos: [TodoItem]?,
        queued: [QueuedMessage],
        changedFileCount: Int?
    ) -> RxCodeSync.SessionSummary {
        let state = stateForSession(summary.id)
        let provider = state.agentProvider ?? summary.agentProvider
        let agentID = agentOwning(projectId: summary.projectId)?.agent.id
        let project = sessionProject(id: summary.projectId)
        let sendMode: QueuedSendMode
        if state.isStreaming, !state.queueDispatchInProgress {
            let steer = canSteer(sessionID: summary.id, fallbackProvider: provider)
            sendMode = provider == .acp ? (steer ? .steerOrInterrupt : .interrupt) : (steer ? .steer : .wait)
        } else {
            sendMode = .wait
        }
        return RxCodeSync.SessionSummary(
            id: summary.id,
            projectId: summary.projectId,
            title: summary.title,
            updatedAt: summary.updatedAt,
            isPinned: summary.isPinned,
            isArchived: summary.isArchived,
            isStreaming: sessionStates[summary.id]?.isStreaming ?? false,
            computerUseStreamID: state.isStreaming && !state.computerUseWindows.isEmpty ? state.activeStreamId : nil,
            attention: mobileAttentionKind(forSessionId: summary.id),
            progress: todos.map(mobileProgressSnapshot(for:)),
            todos: todos,
            queuedMessages: queued.filter { $0.reportedJobIDs == nil }.map { QueuedUserMessage(id: $0.id, text: $0.text) },
            hasUncheckedCompletion: sessionStates[summary.id]?.hasUncheckedCompletion ?? false,
            isInterrupted: summary.hasUnfinishedTurn == true && sessionActivity[summary.id]?.isStreaming != true,
            parentThreadId: summary.parentThreadId,
            threadLabel: summary.threadLabel,
            changedFileCount: changedFileCount,
            queuedSendMode: sendMode,
            voiceProvider: localStudioKind(state.model ?? summary.model ?? "", provider: provider).isStudio ? nil : provider,
            agentProfileID: agentID,
            voiceWorkspaceID: activeWorkspace.id,
            chatModel: agentID != nil ? nil : MobileChatModel(
                provider: provider,
                model: state.model ?? summary.model ?? fallbackModel(for: provider, project: project),
                effort: state.effort(fallingBackTo: summary.effort)
            ),
            pullRequestURL: project.flatMap { pullRequest(forThread: summary, in: $0)?.url.absoluteString }
        )
    }

    func mobileProgressSnapshot(forSessionId id: String) -> SessionProgressSnapshot? {
        mobileTodoItems(forSessionId: id).map(mobileProgressSnapshot(for:))
    }

    private func mobileProgressSnapshot(for todos: [TodoItem]) -> SessionProgressSnapshot {
        SessionProgressSnapshot(
            done: todos.filter { $0.status == .completed }.count,
            total: todos.count,
            inProgress: todos.contains { $0.status == .inProgress }
        )
    }

    func mobileTodoItems(forSessionId id: String) -> [TodoItem]? {
        mobileTodoItems(forSessionId: id, recorded: threadStore.fetchTodoSnapshot(sessionId: id)?.list)
    }

    private func mobileTodoItems(forSessionId id: String, recorded: TodoListSnapshot?) -> [TodoItem]? {
        let transcript = sessionStates[id].flatMap { state in
            TodoExtractor.latestSnapshot(in: state.messages)
        }
        return TodoListSnapshot.latest(transcript: transcript, recorded: recorded)?.items
    }

    func mobileAttentionKind(forSessionId id: String) -> SessionAttentionKind? {
        let requests = mobilePendingRequests.values.filter {
            $0.sessionId.map(resolveCurrentSessionId) == id || $0.relaySessionId.map(resolveCurrentSessionId) == id
        }
        if requests.contains(where: { $0.toolName == "AskUserQuestion" }) {
            return .question
        }
        if !requests.isEmpty || !agentConfirmations(forSession: id).isEmpty {
            return .permission
        }
        return nil
    }

    /// Diff two message arrays for a session and emit `messageAppended` /
    /// `messageUpdated` payloads for each change. Called from `updateState`
    /// and `flushPendingUpdates` so every visible mutation reaches mobile
    /// without per-call site instrumentation.
    func broadcastMobileMessageDiff(
        sessionKey: String,
        prev: [ChatMessage],
        next: [ChatMessage],
        isStreaming: Bool
    ) {
        guard !MobileSyncService.shared.pairedDevices.isEmpty else { return }
        if prev.count == next.count, prev == next { return }
        // Diff against the raw messages (so a CLI result overwrite still counts
        // as a change), but bake the user-decision summary into the broadcast
        // copy so the mobile plan banner clears once a plan is resolved.
        let summaries = sessionStates[sessionKey]?.planDecisionSummaries ?? [:]
        let agentRelaySession = agentRelaySessionID(for: sessionKey)
        let hidesAgentPhotoArguments = agentContext(forSession: sessionKey)?.role == .conversation
        let prevById = Dictionary(uniqueKeysWithValues: prev.map { ($0.id, $0) })
        for message in next {
            let old = prevById[message.id]
            guard old != message else { continue }
            let kind: SessionUpdatePayload.Kind = old == nil ? .messageAppended : .messageUpdated
            let sanitized = messageWithPlanDecisions(message, summaries: summaries, hidesAgentPhotoArguments: hidesAgentPhotoArguments)
            let wireMessage = messageWithAgentFileTransfers(sanitized)
            let revision = agentRelaySession.map { sessionID in
                publishAgentRelayMessage(
                    sessionID: sessionID, kind: kind, message: wireMessage, previous: old, isStreaming: isStreaming
                )
            }
            MobileSyncService.shared.broadcastSessionUpdate(
                sessionID: sessionKey,
                kind: kind,
                message: wireMessage,
                isStreaming: isStreaming,
                agentRelayRevision: revision
            )
        }
    }

    func broadcastMobileSessionStatus(sessionID: String, kind: SessionUpdatePayload.Kind = .statusChanged) {
        guard let summary = mobileSessionSummary(for: sessionID) else { return }
        let agentRelayRevision = agentRelaySessionID(for: sessionID).map { scope in
            kind == .streamingFinished ? publishAgentRelayStreamFinished(sessionID: scope) : nextAgentRelayRevision()
        }
        MobileSyncService.shared.broadcastSessionUpdate(
            sessionID: sessionID,
            kind: kind,
            message: nil,
            isStreaming: summary.isStreaming,
            summary: summary,
            agentRelayRevision: agentRelayRevision
        )
    }

    /// Detection may finish after streaming stops, so a streaming-status refresh
    /// alone can leave mobile's change overview and recorded-file count stale.
    func broadcastMobileFileEditsChanged(sessionID: String, savedCount: Int? = nil) {
        if mobileFullMessageCache?.sessionID == sessionID {
            mobileFullMessageCache = nil
        }
        MobileSyncService.shared.broadcastSessionUpdate(
            sessionID: sessionID,
            kind: .statusChanged,
            message: nil,
            isStreaming: sessionStates[sessionID]?.isStreaming,
            summary: mobileSessionSummary(for: sessionID, savedCount: savedCount),
            fileEditsChanged: true
        )
    }

    /// Keep one prompt on the wire. Only its presentation moves to the main
    /// conversation. The original ID still resolves the waiting helper's call.
    private func mobilePromptRoute(sessionID: String, relay: String?) -> (sessionID: String, subagent: SubagentPromptSource?) {
        let source = resolveCurrentSessionId(sessionID)
        guard let destination = relay.map(resolveCurrentSessionId), destination != source else { return (source, nil) }
        let title = helperPromptSourceTitle(forSession: source) ?? String(localized: "Subagent")
        return (destination, SubagentPromptSource(sessionID: source, title: title))
    }

    /// Wire representation of every `AskUserQuestion` call currently awaiting an
    /// answer, used to mirror the desktop's question queue to mobile.
    func mobilePendingQuestionPayloads() -> [PendingQuestionPayload] {
        mobilePendingRequests.values
            .filter { $0.toolName == "AskUserQuestion" }
            .compactMap { request in
                guard let sessionId = request.sessionId,
                      let data = try? JSONEncoder().encode(request.toolInput),
                      let json = String(data: data, encoding: .utf8)
                else { return nil }
                let route = mobilePromptRoute(sessionID: sessionId, relay: request.relaySessionId)
                return PendingQuestionPayload(
                    toolUseID: request.id,
                    sessionID: route.sessionID,
                    toolInputJSON: json,
                    subagent: route.subagent
                )
            }
    }

    /// Broadcast the current `AskUserQuestion` queue to paired mobile devices.
    /// Called whenever the queue changes (a question is added or resolved) so
    /// mobile mirrors it exactly — additions and retractions alike.
    func broadcastMobileQuestionQueue() {
        guard !MobileSyncService.shared.pairedDevices.isEmpty else { return }
        MobileSyncService.shared.broadcastQuestionQueue(mobilePendingQuestionPayloads())
    }

    /// The same queue is sent on arrival, resolution and reconnect. The phone
    /// echoes the opaque prompt ID for IDE, tool permission and computer-use
    /// confirmations.
    func mobilePendingConfirmationPayloads() -> [PendingConfirmationPayload] {
        let idePrompts = agentPrompts.confirmations.map { confirmation in
            let route = mobilePromptRoute(sessionID: confirmation.sessionKey, relay: confirmation.relaySessionKey)
            return PendingConfirmationPayload(
                id: confirmation.id.uuidString,
                sessionID: route.sessionID,
                projectID: route.subagent == nil ? confirmation.projectId : projectID(forPromptSession: route.sessionID),
                title: confirmation.request.title,
                message: confirmation.request.message,
                confirmLabel: confirmation.request.confirmLabel,
                cancelLabel: confirmation.request.cancelLabel,
                isDestructive: confirmation.request.isDestructive,
                subagent: route.subagent
            )
        }
        let permissionPrompts = mobilePendingRequests.values.sorted { $0.id < $1.id }.compactMap { request -> PendingConfirmationPayload? in
            guard request.needsMobileConfirmation, let sessionID = request.sessionId else { return nil }
            let route = mobilePromptRoute(sessionID: sessionID, relay: request.relaySessionId)
            let isComputerUse = ComputerUsePresentation.recognizes(request.toolName)
            let detail = request.mobilePermissionDetail
            return PendingConfirmationPayload(
                id: request.promptID.uuidString,
                sessionID: route.sessionID,
                projectID: projectID(forPromptSession: route.sessionID),
                title: isComputerUse
                    ? String(localized: "Confirm computer use")
                    : String(localized: "Allow \(request.toolName)?"),
                message: isComputerUse
                    ? String(localized: "Allow the agent to control your Mac for the rest of this session?")
                    : detail.summary ?? detail.inputJSON,
                confirmLabel: isComputerUse ? String(localized: "Confirm for This Session") : String(localized: "Allow"),
                cancelLabel: isComputerUse ? String(localized: "Reject") : String(localized: "Deny"),
                isDestructive: false,
                permission: detail,
                subagent: route.subagent
            )
        }
        return idePrompts + permissionPrompts
    }

    func mobileConfirmationQueuePayload() -> ConfirmationQueuePayload {
        var plans: [RelayedPlanPayload] = []
        for (id, state) in sessionStates where state.isStreaming && state.planRelaySessionKey != nil {
            let route = mobilePromptRoute(sessionID: id, relay: state.planRelaySessionKey)
            guard let source = route.subagent else { continue }
            for plan in Self.actionablePlans(in: state) {
                plans.append(RelayedPlanPayload(sessionID: route.sessionID, subagent: source,
                                                toolUseID: plan.toolCallId, markdown: plan.markdown))
            }
        }
        plans.sort { $0.subagent.sessionID < $1.subagent.sessionID }
        return ConfirmationQueuePayload(confirmations: mobilePendingConfirmationPayloads(), relayedPlans: plans)
    }

    /// Broadcast the current confirmation queue to paired mobile devices.
    func broadcastMobileConfirmationQueue() {
        guard !mobileSyncObservers.isEmpty, !MobileSyncService.shared.pairedDevices.isEmpty else { return }
        MobileSyncService.shared.broadcastConfirmationQueue(mobileConfirmationQueuePayload())
    }

    func broadcastMobileSessionRedirect(from previousSessionID: String, to sessionID: String) {
        guard previousSessionID != sessionID,
              let summary = mobileSessionSummary(for: sessionID)
        else { return }
        if let scope = agentRelaySessionID(for: sessionID) {
            publishAgentRelaySessionRedirect(to: scope)
        }
        MobileSyncService.shared.broadcastSessionUpdate(
            sessionID: sessionID,
            kind: .statusChanged,
            message: nil,
            isStreaming: summary.isStreaming,
            summary: summary,
            previousSessionID: previousSessionID
        )
        scheduleMobileSnapshotBroadcast()
    }

    func mobileBranchBriefings() -> [MobileBranchBriefing] {
        let knownProjectIds = Set(projects.map(\.id))
        return threadStore.allBranchBriefingItems()
            .filter { knownProjectIds.contains($0.projectId) }
            .map {
                MobileBranchBriefing(
                    projectId: $0.projectId,
                    branch: $0.branch,
                    briefing: $0.briefing,
                    updatedAt: $0.updatedAt,
                    createdAt: $0.createdAt,
                    day: $0.day
                )
            }
    }

    func mobileThreadSummaries() -> [MobileThreadSummary] {
        let knownProjectIds = Set(projects.map(\.id))
        // Exclude `[Code Review]` threads — they aren't briefing threads.
        let reviewIds = codeReviewThreadIds
        return threadStore.allThreadSummaryItems()
            .filter { knownProjectIds.contains($0.projectId) && !reviewIds.contains($0.sessionId) }
            .map {
                MobileThreadSummary(
                    sessionId: $0.sessionId,
                    projectId: $0.projectId,
                    branch: $0.branch,
                    title: $0.title,
                    summary: $0.summary,
                    updatedAt: $0.updatedAt,
                    createdAt: $0.createdAt
                )
            }
    }

    func mobileCIStatuses() -> [MobileProjectCIStatus] {
        let knownProjectIds = Set(projects.map(\.id))
        return ciStatusByProject
            .filter { knownProjectIds.contains($0.key) }
            .map { MobileProjectCIStatus(projectId: $0.key, status: $0.value) }
            .sorted { lhs, rhs in
                let leftName = projects.first(where: { $0.id == lhs.projectId })?.name ?? ""
                let rightName = projects.first(where: { $0.id == rhs.projectId })?.name ?? ""
                return leftName.localizedCaseInsensitiveCompare(rightName) == .orderedAscending
            }
    }

    func mobileSettingsSnapshot() -> MobileSettingsSnapshot {
        // Tasks launched from mobile run on this Mac, including local agents.
        let sections = availableAgentModelSections(includeFlowcy: true)
        let models = sections.flatMap(\.models)
        var levelsByModel: [String: [ReasoningLevel]] = [:]
        for model in models {
            levelsByModel[model.key] = reasoningLevels(for: model.provider, model: model.id)
        }
        return MobileSettingsSnapshot(
            selectedAgentProvider: selectedAgentProvider,
            selectedModel: defaultModelSelection(for: nil).model,
            selectedACPClientId: selectedACPClientId,
            selectedEffort: selectedEffort,
            permissionMode: permissionMode,
            summarizationProvider: summarizationProvider.rawValue,
            summarizationProviderDisplayName: summarizationProvider.displayNameText,
            openAISummarizationEndpoint: openAISummarizationEndpoint,
            openAISummarizationModel: openAISummarizationModel,
            notificationsEnabled: notificationsEnabled,
            focusMode: focusMode,
            autoArchiveEnabled: autoArchiveEnabled,
            archiveRetentionDays: archiveRetentionDays,
            autoPreviewSettings: autoPreviewSettings,
            availableEfforts: ["auto"] + availableEfforts,
            reasoningLevelsByModel: levelsByModel,
            availableModels: models,
            modelSections: sections,
            availableSummarizationProviders: SummarizationProvider.availableCases.map {
                SummarizationProviderOption(id: $0.rawValue, displayName: $0.displayNameText)
            },
            openAISummarizationModels: openAISummarizationModels
        )
    }

    /// Current branch, local branches and dirty state for each project. Only one
    /// sweep runs at a time. Callers that arrive during a sweep share the next
    /// one, so they still see any change they just made.
    func mobileProjectBranches() async -> [ProjectBranchInfo] {
        if let queuedMobileBranchSweep { return await queuedMobileBranchSweep.value }
        let running = mobileBranchSweep
        let sweep = Task { @MainActor [weak self] () -> [ProjectBranchInfo] in
            _ = await running?.value
            guard let self else { return [] }
            queuedMobileBranchSweep = nil
            return await loadMobileProjectBranches()
        }
        queuedMobileBranchSweep = sweep
        mobileBranchSweep = sweep
        return await sweep.value
    }

    /// Reads a few projects at a time. Starting git for every project at once
    /// slows other git checks past their deadline.
    private func loadMobileProjectBranches() async -> [ProjectBranchInfo] {
        var inputs = projects.map { (id: $0.id, path: $0.path) }[...]
        return await withTaskGroup(of: ProjectBranchInfo?.self) { group in
            func addNext() {
                guard let input = inputs.popFirst() else { return }
                group.addTask {
                    async let current = GitHelper.currentBranch(at: input.path)
                    async let list = GitHelper.listLocalBranches(at: input.path)
                    async let status = GitHelper.run(["status", "--porcelain"], at: input.path, timeout: 30)
                    guard let branch = await current else { return nil }
                    let branches = await list
                    // `nil` (git call failed / not a repo) stays "unknown" so the
                    // Commit All action isn't hidden on a transient git error.
                    let dirty = (await status).map {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    return ProjectBranchInfo(
                        projectId: input.id,
                        currentBranch: branch,
                        availableBranches: branches.isEmpty ? nil : branches,
                        hasUncommittedChanges: dirty
                    )
                }
            }
            for _ in 0..<4 { addNext() }
            var result: [ProjectBranchInfo] = []
            for await info in group {
                if let info { result.append(info) }
                addNext()
            }
            return result
        }
    }

    func applyMobileSettingsUpdate(_ update: MobileSettingsUpdatePayload) {
        if let provider = update.selectedAgentProvider {
            selectedAgentProvider = provider
        }
        if let model = update.selectedModel {
            selectedModel = model
        }
        if let clientId = update.selectedACPClientId {
            selectedACPClientId = clientId
        }
        if let effort = update.selectedEffort, effort == "auto" || availableEfforts.contains(effort) {
            selectedEffort = effort
        }
        if let mode = update.permissionMode {
            permissionMode = mode
        }
        if let rawProvider = update.summarizationProvider,
           let provider = SummarizationProvider(rawValue: rawProvider),
           SummarizationProvider.availableCases.contains(provider) {
            summarizationProvider = provider
        }
        if let model = update.openAISummarizationModel {
            openAISummarizationModel = model
        }
        if let enabled = update.notificationsEnabled {
            notificationsEnabled = enabled
        }
        if let enabled = update.focusMode {
            focusMode = enabled
        }
        if let enabled = update.autoArchiveEnabled {
            autoArchiveEnabled = enabled
        }
        if let days = update.archiveRetentionDays {
            archiveRetentionDays = max(1, min(365, days))
        }
        if let previews = update.autoPreviewSettings {
            autoPreviewSettings = previews
        }
    }
}
