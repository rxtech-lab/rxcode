import Foundation

extension SnapshotPayload {
    /// The relay rejects envelopes over 10 MiB. Encryption output is sent as
    /// Base64 inside JSON, which adds more than a third to the encoded payload.
    public static let maximumEncodedBytes = 6_000_000

    /// Returns a snapshot within `maximumBytes`, leaving out the oldest archived
    /// sessions and thread summaries first. Returns nil when the rest is too large.
    @concurrent public func fitting(maximumBytes: Int = maximumEncodedBytes) async throws -> SnapshotPayload? {
        try await fittingWithSize(maximumBytes: maximumBytes)?.snapshot
    }

    /// Reuse the existing JSON budget calculation for diagnostics. This includes
    /// conservative array separators but excludes the transport envelope.
    @concurrent public func fittingWithSize(maximumBytes: Int = maximumEncodedBytes) async throws
        -> (snapshot: SnapshotPayload, budgetBytes: Int)? {
        let encoder = JSONEncoder()
        let summaries = threadSummaries ?? []
        func isRequired(_ session: SessionSummary) -> Bool {
            !session.isArchived || session.isPinned || session.isStreaming || session.id == activeSessionID
        }
        let required = sessions.filter(isRequired)
        var remaining = try maximumBytes
            - encoder.encode(replacing(sessions: required, threadSummaries: threadSummaries.map { _ in [] })).count
        guard remaining >= 0 else { return nil }

        var keptSessions = Set(required.map(\.id))
        var keptSummaries = Set<String>()
        // One extra byte per item covers the comma between array elements.
        func take(_ size: Int) -> Bool {
            guard size <= remaining else { return false }
            remaining -= size
            return true
        }
        let recentSummaries = summaries.sorted { $0.updatedAt > $1.updatedAt }
        for summary in recentSummaries where keptSessions.contains(summary.sessionId) {
            guard take(try encoder.encode(summary).count + 1) else { break }
            keptSummaries.insert(summary.sessionId)
        }
        // Keep an archived session together with its summary.
        let summaryBySession = Dictionary(summaries.map { ($0.sessionId, $0) }) { first, _ in first }
        for session in sessions.filter({ !isRequired($0) }).sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let summary = summaryBySession[session.id]
            let summarySize = try summary.map { try encoder.encode($0).count + 1 } ?? 0
            guard take(try encoder.encode(session).count + 1 + summarySize) else { break }
            keptSessions.insert(session.id)
            if summary != nil { keptSummaries.insert(session.id) }
        }
        // Summaries can outlive their session.
        let allSessions = Set(sessions.map(\.id))
        for summary in recentSummaries where !allSessions.contains(summary.sessionId) {
            guard take(try encoder.encode(summary).count + 1) else { break }
            keptSummaries.insert(summary.sessionId)
        }
        let fitted = replacing(
            sessions: sessions.filter { keptSessions.contains($0.id) },
            threadSummaries: threadSummaries?.filter { keptSummaries.contains($0.sessionId) }
        )
        return (fitted, maximumBytes - remaining)
    }

    func replacing(
        sessions: [SessionSummary], threadSummaries: [MobileThreadSummary]?, threadPages: [ProjectThreadPages]? = nil
    ) -> SnapshotPayload {
        SnapshotPayload(
            projects: projects,
            sessions: sessions,
            branchBriefings: branchBriefings,
            briefingPlans: briefingPlans,
            briefingDocuments: briefingDocuments,
            usageDashboard: usageDashboard,
            threadSummaries: threadSummaries,
            ciStatuses: ciStatuses,
            settings: settings,
            activeSessionID: activeSessionID,
            activeSessionMessages: activeSessionMessages,
            activeSessionHasMore: activeSessionHasMore,
            projectBranches: projectBranches,
            usage: usage,
            hostMetrics: hostMetrics,
            runProfiles: runProfiles,
            runTasks: runTasks,
            webProxy: webProxy,
            seq: seq,
            voiceCalls: voiceCalls,
            agentRelayRevision: agentRelayRevision,
            activeSessionAgentMessageDeletions: activeSessionAgentMessageDeletions,
            threadPages: threadPages ?? self.threadPages,
            briefingRevision: briefingRevision,
            historyOnly: historyOnly,
            historyOrder: historyOrder
        )
    }
}
