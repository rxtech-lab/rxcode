import Foundation
import RxCodeCore
import RxCodeSync
import os

// MARK: - Older threads

extension MobileAppState {
    /// Applies a snapshot's sessions without losing older pages already loaded.
    func mergedSessions(from snapshot: SnapshotPayload) -> [SessionSummary] {
        let pages = snapshot.threadPages ?? []
        let pagesByProject = Dictionary(pages.map { ($0.projectId, $0) }) { first, _ in first }
        if threadPages != pagesByProject { threadPages = pagesByProject }
        var loaded = loadedThreadPages
        let merged = loaded.merge(sessions: snapshot.sessions, pages: pages, known: sessions)
        if loadedThreadPages != loaded { loadedThreadPages = loaded }
        return merged
    }

    /// Reads ranges again that changed on the Mac outside the snapshot, such as
    /// an older thread that was deleted there.
    func refreshStaleThreadPages() {
        guard activeSessionID == nil else { return }
        for project in loadedThreadPages.stale where !loadingThreadPages.contains(project) {
            guard let page = threadPages[project], let start = page.cursor,
                  let position = loadedThreadPages.positions[project] else { continue }
            let loadedCount = max(page.olderCount - position.remainingCount, ThreadPaging.pageSize)
            Task { await requestThreadPage(in: project, after: start, limit: loadedCount, isRefresh: true) }
        }
    }

    /// Threads of a project on the Mac, including the ones not loaded yet.
    func threadCount(in project: UUID) -> Int {
        threadPages[project]?.threadCount ?? sessionListIndex.projects[project]?.threadCount ?? 0
    }

    func lastActivity(in project: UUID) -> Date? {
        [threadPages[project]?.lastActivity, sessionListIndex.projects[project]?.lastActivity]
            .compactMap { $0 }.max()
    }

    func hasOlderThreads(in project: UUID) -> Bool {
        (loadedThreadPages.positions[project]?.remainingCount ?? threadPages[project]?.olderCount ?? 0) > 0
    }

    /// Whether the thread belongs to the history outside the latest snapshot.
    func isOlderThread(_ session: SessionSummary) -> Bool {
        threadPages[session.projectId]?.cursor?.precedes(session) == true
    }

    func loadOlderThreads(in project: UUID) async {
        guard hasOlderThreads(in: project), !loadingThreadPages.contains(project),
              let page = threadPages[project], let start = loadedThreadPages.begin(page) else { return }
        await requestThreadPage(in: project, after: start, limit: ThreadPaging.pageSize, isRefresh: false)
    }

    func threadPage(_ request: ThreadPageRequest) async throws -> ThreadPageResult {
        #if DEBUG
        if let threadPageFixture { return try await threadPageFixture(request) }
        #endif
        return try await autopilotSend(.project, .threadPage, body: request, as: ThreadPageResult.self)
    }

    private func requestThreadPage(in project: UUID, after start: ThreadPageCursor, limit: Int, isRefresh: Bool) async {
        guard loadingThreadPages.insert(project).inserted else { return }
        defer { loadingThreadPages.remove(project) }
        failedThreadPages.remove(project)
        let desktop = pairedDesktopPubkey
        do {
            let result = try await threadPage(ThreadPageRequest(
                projectId: project, archived: false, after: start, limit: limit
            ))
            // A snapshot may have dropped this history while the page was in flight.
            guard desktop == pairedDesktopPubkey, let position = loadedThreadPages.positions[project],
                  isRefresh || position.cursor == start else { return }
            sessions = loadedThreadPages.apply(result, after: start, project: project, to: sessions)
        } catch {
            guard desktop == pairedDesktopPubkey else { return }
            logger.error("[MobileSync] older threads failed project=\(project.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            // The next snapshot starts a failed refresh again.
            if !isRefresh { failedThreadPages.insert(project) }
        }
    }

    func resetThreadPages() {
        threadPages = [:]
        loadedThreadPages = LoadedThreadPages()
        loadingThreadPages = []
        failedThreadPages = []
    }
}
