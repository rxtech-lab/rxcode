import Foundation
import RxCodeCore
import RxCodeSync

extension AppState {
    func handleMobileSearchRequest(_ request: SearchRequestPayload, fromHex hex: String) async {
        let result = await combinedThreadAndDocsSearch(query: request.query, limit: request.limit)
        let payload = SearchResultsPayload(
            clientRequestID: request.clientRequestID,
            query: request.query,
            projectIDs: result.projectIDs,
            threadHits: result.threadHits,
            docHits: result.docHits
        )
        await MobileSyncService.shared.send(.searchResults(payload), toHex: hex)
    }

    /// Runs one query across both corpora the desktop owns: its on-device thread
    /// index (semantic + title match) and the rxlab docs service. Shared by the
    /// legacy `searchResults` relay and the `searchThreadsAndDocs` autopilot RPC
    /// so both stay in lockstep. Docs are best-effort — a signed-out desktop or a
    /// docs-service error collapses to an empty docs list and never fails the
    /// thread search. Mirrors the desktop overlay's global docs search
    /// (GlobalSearchOverlay).
    func combinedThreadAndDocsSearch(
        query: String,
        limit: Int
    ) async -> (projectIDs: [UUID], threadHits: [SearchHit], docHits: [DocsSearchHit]) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], [], []) }

        let cappedLimit = max(limit, 1)
        let knownProjectIDs = Set(projects.map(\.id)).union([Project.globalChatID])
        let summaries = allSessionSummaries.filter { knownProjectIDs.contains($0.projectId) }
        let summaryByID = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })

        let semantic = await searchService.search(trimmed, limit: cappedLimit)

        var threadHitByID: [String: SearchHit] = [:]
        for group in semantic {
            for hit in group.hits {
                guard let summary = summaryByID[hit.threadId] else { continue }
                let title = ChatSession.stripAttachmentMarkers(from: summary.title)
                threadHitByID[hit.threadId] = SearchHit(
                    sessionID: hit.threadId,
                    projectID: hit.projectId,
                    title: title.isEmpty ? ChatSession.defaultTitle : title,
                    snippet: hit.snippet,
                    updatedAt: summary.updatedAt,
                    score: hit.score
                )
            }
        }

        let lowered = trimmed.lowercased()
        for summary in summaries where threadHitByID[summary.id] == nil {
            let cleaned = ChatSession.stripAttachmentMarkers(from: summary.title)
            guard cleaned.lowercased().contains(lowered) else { continue }
            let title = cleaned.isEmpty ? ChatSession.defaultTitle : cleaned
            threadHitByID[summary.id] = SearchHit(
                sessionID: summary.id,
                projectID: summary.projectId,
                title: title,
                snippet: title,
                updatedAt: summary.updatedAt,
                score: 0
            )
        }

        let threadHits = threadHitByID.values
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.updatedAt > rhs.updatedAt
            }
            .prefix(cappedLimit)

        let projectIDs = projects
            .filter { project in
                project.name.lowercased().contains(lowered)
                    || project.path.lowercased().contains(lowered)
            }
            .map(\.id)

        let docHits = (try? await docs.search(query: trimmed, repo: nil, limit: cappedLimit)) ?? []

        return (projectIDs, Array(threadHits), docHits)
    }

    /// User-triggered full reindex of every thread. Wipes cached embeddings,
    /// then re-embeds every thread. Updates `reindexProgress` so the UI can
    /// render a counter.
    func reindexAllThreads() async {
        guard reindexProgress == nil else { return }
        reindexProgress = (0, 0)
        let searchService = self.searchService
        let threadStore = self.threadStore
        let persistence = self.persistence
        await searchService.reindexAll(
            loadAll: { @MainActor in threadStore.loadAllSummaries() },
            loadFull: { @MainActor [weak self] summary -> ChatSession? in
                let cwd = self?.projects.first(where: { $0.id == summary.projectId })?.path ?? ""
                return await persistence.loadFullSession(summary: summary, cwd: cwd)
            },
            progress: { [weak self] done, total in
                Task { @MainActor [weak self] in self?.reindexProgress = (done, total) }
            }
        )
        reindexProgress = nil
    }
}
