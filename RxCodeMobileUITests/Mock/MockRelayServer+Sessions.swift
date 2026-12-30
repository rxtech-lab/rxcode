import Foundation
import Network
import RxCodeCore
import RxCodeSync

extension MockRelayServer {
    // MARK: - Snapshot assembly

    func sendAgentHub(on connection: NWConnection) {
        if let hub = baseFixtures.agentHub {
            send(.agentHubUpdate(.init(snapshot: hub)), on: connection)
        }
    }

    /// Builds a `snapshot` payload reflecting the current base fixtures plus
    /// any sessions that were created at runtime via `newSessionRequest`.
    func currentSnapshot(activeSessionID: String?) -> SnapshotPayload {
        var sessions = baseFixtures.sessions + dynamicSessions
        var usage: MobileUsageSnapshot?
        var dashboard: UsageDashboard?
        if let settings {
            for index in sessions.indices {
                sessions[index].chatModel = chatSelections[sessions[index].id] ?? MobileChatModel(
                    provider: settings.selectedAgentProvider, model: settings.selectedModel, effort: settings.selectedEffort
                )
            }
            let soon = Date.now.addingTimeInterval(7200)
            let later = Date.now.addingTimeInterval(345600)
            usage = MobileUsageSnapshot(
                claudeCode: .init(fiveHourPercent: 34, sevenDayPercent: 62, fiveHourResetsAt: soon, sevenDayResetsAt: later),
                codex: .init(fiveHourPercent: 18, sevenDayPercent: 43, fiveHourResetsAt: soon, sevenDayResetsAt: later)
            )
            dashboard = UsageDashboard(snapshots: [
                .init(id: UUID(), pluginID: ACPUsageProvider.antigravity.pluginID, title: "Antigravity", scope: "", period: "",
                      metrics: [.init("0:5h", "Gemini · 5-hour", value: 27, unit: "%", resetsAt: soon),
                                .init("1:weekly", "Claude · Weekly", value: 56, unit: "%", resetsAt: later)])
            ])
        }
        let threadSummaries = baseFixtures.threadSummaries + dynamicThreadSummaries
        let messages = activeSessionID.flatMap { id in
            dynamicMessagesBySession[id] ?? baseFixtures.messagesBySession[id]
        }
        return SnapshotPayload(
            projects: baseFixtures.projects,
            sessions: sessions,
            branchBriefings: baseFixtures.branchBriefings,
            briefingPlans: baseFixtures.briefingPlans,
            briefingDocuments: baseFixtures.briefingDocuments,
            usageDashboard: dashboard,
            threadSummaries: threadSummaries,
            settings: settings,
            activeSessionID: activeSessionID,
            activeSessionMessages: messages,
            activeSessionHasMore: holdsOlderMessages && messages?.isEmpty == false,
            projectBranches: projectBranches,
            usage: usage,
            hostMetrics: nil,
            runProfiles: nil,
            runTasks: nil,
            webProxy: nil,
            voiceCalls: baseFixtures.voiceCalls
        )
    }

    /// Materializes a fresh pending session + thread summary + canned transcript
    /// for a `newSessionRequest`. The real desktop first exposes a temporary
    /// pending-mobile id, then later redirects it to the agent's real session id
    /// after the stream result arrives; the mock mirrors that so navigation
    /// regressions around stale ids are covered.
    func registerNewSession(for request: NewSessionRequestPayload) -> (pendingID: String, sessionID: String) {
        newSessionCounter += 1
        let sessionID = "sess-new-\(newSessionCounter)"
        let pendingID = "pending-mobile-ui-\(newSessionCounter)"
        let now = Date(timeIntervalSince1970: 1_716_000_000)
        let title = request.initialText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(60)
            .description ?? "New Thread"
        // The briefing detail's branch is plumbed through `preferredBranch`, but
        // the mock doesn't actually receive it on the wire — fall back to the
        // first briefing's branch for that project so the new thread lands in
        // the same briefing group the test is asserting against.
        let branch = baseFixtures.branchBriefings
            .first(where: { $0.projectId == request.projectID })?.branch ?? "main"

        let session = SessionSummary(
            id: pendingID,
            projectId: request.projectID,
            title: title,
            updatedAt: now,
            isPinned: false,
            isArchived: false
        )
        let summary = MobileThreadSummary(
            sessionId: pendingID,
            projectId: request.projectID,
            branch: branch,
            title: title,
            summary: "",
            updatedAt: now
        )
        var transcript: [ChatMessage] = []
        if let text = request.initialText, !text.isEmpty {
            transcript.append(ChatMessage(role: .user, content: text, timestamp: now))
        }
        transcript.append(ChatMessage(
            role: .assistant,
            content: "Assistant reply inside \(title).",
            isResponseComplete: true,
            timestamp: now
        ))

        dynamicSessions.append(session)
        dynamicThreadSummaries.append(summary)
        dynamicMessagesBySession[pendingID] = transcript
        return (pendingID, sessionID)
    }

    /// Completes the pending-mobile -> real-session transition that desktop
    /// sends after the agent returns its authoritative id.
    func completeNewSessionRedirect(from pendingID: String, to sessionID: String, on connection: NWConnection) {
        guard let pendingSession = dynamicSessions.first(where: { $0.id == pendingID }) else { return }
        let finalSession = SessionSummary(
            id: sessionID,
            projectId: pendingSession.projectId,
            title: pendingSession.title,
            updatedAt: pendingSession.updatedAt,
            isPinned: pendingSession.isPinned,
            isArchived: pendingSession.isArchived,
            isStreaming: false,
            attention: pendingSession.attention,
            progress: pendingSession.progress,
            todos: pendingSession.todos,
            queuedMessages: pendingSession.queuedMessages,
            hasUncheckedCompletion: pendingSession.hasUncheckedCompletion
        )

        let pendingSummary = dynamicThreadSummaries.first { $0.sessionId == pendingID }
        let finalThreadSummary = MobileThreadSummary(
            sessionId: sessionID,
            projectId: pendingSummary?.projectId ?? pendingSession.projectId,
            branch: pendingSummary?.branch ?? "main",
            title: pendingSummary?.title ?? pendingSession.title,
            summary: pendingSummary?.summary ?? "",
            updatedAt: pendingSummary?.updatedAt ?? pendingSession.updatedAt
        )

        dynamicSessions.removeAll { $0.id == pendingID || $0.id == sessionID }
        dynamicSessions.append(finalSession)
        dynamicThreadSummaries.removeAll { $0.sessionId == pendingID || $0.sessionId == sessionID }
        dynamicThreadSummaries.append(finalThreadSummary)
        dynamicMessagesBySession[sessionID] = dynamicMessagesBySession.removeValue(forKey: pendingID)

        send(.sessionUpdate(SessionUpdatePayload(
            sessionID: sessionID,
            kind: .statusChanged,
            message: nil,
            isStreaming: false,
            summary: finalSession,
            previousSessionID: pendingID
        )), on: connection)
        send(.snapshot(currentSnapshot(activeSessionID: sessionID)), on: connection)
    }
}
