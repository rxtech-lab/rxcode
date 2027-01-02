import Foundation
import RxCodeCore

/// The fields that place a thread in a project's paged history.
public protocol ThreadPageItem {
    var id: String { get }
    var projectId: UUID { get }
    var updatedAt: Date { get }
    var isPinned: Bool { get }
    var isArchived: Bool { get }
    var threadLabel: String? { get }
    var parentThreadId: String? { get }
}

extension SessionSummary: ThreadPageItem {}
extension ChatSession.Summary: ThreadPageItem {}

extension ThreadPageItem {
    /// Pinned threads and side chats always travel in the snapshot.
    var isInOpenPages: Bool {
        !isArchived && !isPinned && threadLabel != ChatSession.sideChatLabel
    }
}

/// The last thread of a page. Pages list the newest thread first.
public struct ThreadPageCursor: Codable, Sendable, Equatable {
    public let updatedAt: Date
    public let id: String

    public init(updatedAt: Date, id: String) {
        self.updatedAt = updatedAt
        self.id = id
    }

    init(_ item: some ThreadPageItem) {
        self.init(updatedAt: item.updatedAt, id: item.id)
    }

    /// Whether `other` is listed after this position.
    func precedes(_ other: ThreadPageCursor) -> Bool {
        updatedAt == other.updatedAt ? id < other.id : updatedAt > other.updatedAt
    }

    public func precedes(_ item: some ThreadPageItem) -> Bool { precedes(ThreadPageCursor(item)) }
}

/// Describes the threads of one project that a paged snapshot left out.
public struct ProjectThreadPages: Codable, Sendable, Equatable {
    public let projectId: UUID
    /// All threads that are not archived, including the ones left out.
    public let threadCount: Int
    public let archivedCount: Int
    public let lastActivity: Date?
    /// Where the page after the snapshot starts. Nil when nothing was left out.
    public let cursor: ThreadPageCursor?
    /// Pageable threads listed after `cursor`.
    public let olderCount: Int

    public init(projectId: UUID, threadCount: Int, archivedCount: Int, lastActivity: Date?,
                cursor: ThreadPageCursor?, olderCount: Int) {
        self.projectId = projectId
        self.threadCount = threadCount
        self.archivedCount = archivedCount
        self.lastActivity = lastActivity
        self.cursor = cursor
        self.olderCount = olderCount
    }
}

public struct ThreadPageRequest: Codable, Sendable {
    public let projectId: UUID
    public let archived: Bool
    /// Nil starts with the newest thread.
    public let after: ThreadPageCursor?
    public let limit: Int

    public init(projectId: UUID, archived: Bool, after: ThreadPageCursor?, limit: Int) {
        self.projectId = projectId
        self.archived = archived
        self.after = after
        self.limit = limit
    }
}

public struct ThreadPageResult: Codable, Sendable {
    public let sessions: [SessionSummary]
    /// The last thread of this page, or the requested position when it is empty.
    public let cursor: ThreadPageCursor?
    public let remainingCount: Int

    public init(sessions: [SessionSummary], cursor: ThreadPageCursor?, remainingCount: Int) {
        self.sessions = sessions
        self.cursor = cursor
        self.remainingCount = remainingCount
    }
}

public enum ThreadPaging {
    public static let pageSize = 30
    public static let maximumPageSize = 200

    /// Selects one page from every known thread.
    public static func page<Item: ThreadPageItem>(
        of threads: [Item], for request: ThreadPageRequest
    ) -> (items: [Item], cursor: ThreadPageCursor?, remainingCount: Int) {
        let listed = threads.filter { thread in
            thread.projectId == request.projectId
                && (request.archived ? thread.isArchived : thread.isInOpenPages)
                && request.after.map { $0.precedes(thread) } ?? true
        }.sorted { ThreadPageCursor($0).precedes($1) }
        let items = Array(listed.prefix(min(max(1, request.limit), maximumPageSize)))
        return (items, items.last.map { ThreadPageCursor($0) } ?? request.after, listed.count - items.count)
    }
}

extension SnapshotPayload {
    /// Keeps the first page of each project and every thread the phone needs
    /// immediately. `opened` lists the threads this phone recently viewed.
    public func pagingThreads(opened: Set<String> = [], pageSize: Int = ThreadPaging.pageSize) -> SnapshotPayload {
        let plans = Set(sessions.lazy.filter { $0.threadLabel == ChatSession.codingPlanLabel }.map(\.id))
        var kept = Set<String>()
        var pages: [ProjectThreadPages] = []
        for (project, threads) in Dictionary(grouping: sessions, by: \.projectId) {
            let first = ThreadPaging.page(of: threads, for: ThreadPageRequest(
                projectId: project, archived: false, after: nil, limit: pageSize
            ))
            kept.formUnion(first.items.map(\.id))
            pages.append(ProjectThreadPages(
                projectId: project,
                threadCount: threads.count { thread in
                    // Side chats of a plan open from the plan, not the thread list.
                    let isPlanSideChat = thread.threadLabel == ChatSession.sideChatLabel
                        && thread.parentThreadId.map(plans.contains) == true
                    return !thread.isArchived && !isPlanSideChat
                },
                archivedCount: threads.count(where: \.isArchived),
                lastActivity: threads.map(\.updatedAt).max(),
                cursor: first.remainingCount > 0 ? first.cursor : nil,
                olderCount: first.remainingCount
            ))
        }
        for session in sessions {
            let isLive = session.isStreaming || session.attention != nil || session.queuedMessages?.isEmpty == false
            if isLive || session.id == activeSessionID || opened.contains(session.id)
                || (!session.isArchived && !session.isInOpenPages) {
                kept.insert(session.id)
            }
        }
        // Keep a review or implementation with the thread it belongs to.
        let selected = kept
        for session in sessions where !session.isArchived {
            guard let parent = session.parentThreadId else { continue }
            if selected.contains(parent) { kept.insert(session.id) }
            if selected.contains(session.id) { kept.insert(parent) }
        }
        return replacing(
            sessions: sessions.filter { kept.contains($0.id) },
            threadSummaries: briefingRevision == nil ? threadSummaries : threadSummaries?.filter { kept.contains($0.sessionId) },
            threadPages: pages.sorted { $0.projectId.uuidString < $1.projectId.uuidString }
        )
    }
}

/// The older pages a phone has loaded, kept across snapshots.
public struct LoadedThreadPages: Sendable, Equatable {
    public struct Position: Sendable, Equatable {
        public let cursor: ThreadPageCursor
        public let remainingCount: Int
    }

    /// The end of the loaded history per project. Projects without an entry hold
    /// only what the snapshot carried.
    public private(set) var positions: [UUID: Position] = [:]
    /// Projects whose loaded pages no longer match the Mac.
    public private(set) var stale: Set<UUID> = []

    public init() {}

    /// Starts following a project before its first request, so a thread that a
    /// new snapshot pushes out of the first page is not lost.
    public mutating func begin(_ page: ProjectThreadPages) -> ThreadPageCursor? {
        if let position = positions[page.projectId] { return position.cursor }
        guard let cursor = page.cursor else { return nil }
        positions[page.projectId] = Position(cursor: cursor, remainingCount: page.olderCount)
        return cursor
    }

    /// Returns the snapshot's sessions plus the older ones already loaded.
    public mutating func merge(
        sessions: [SessionSummary], pages: [ProjectThreadPages], known: [SessionSummary]
    ) -> [SessionSummary] {
        let previous = positions
        positions = [:]
        stale = []
        guard !previous.isEmpty else { return sessions }
        let received = Set(sessions.map(\.id))
        var retained: [SessionSummary] = []
        for page in pages {
            guard let start = page.cursor, let position = previous[page.projectId],
                  !position.cursor.precedes(start) else { continue }
            func isLoaded(_ session: SessionSummary) -> Bool {
                session.projectId == page.projectId && session.isInOpenPages
                    && start.precedes(session) && !position.cursor.precedes(session)
            }
            let kept = known.filter { !received.contains($0.id) && isLoaded($0) }
            positions[page.projectId] = position
            retained += kept
            // Threads changed on the Mac outside the snapshot. Keep the rows
            // until the caller has loaded this range again.
            if kept.count + sessions.count(where: isLoaded) + position.remainingCount != page.olderCount {
                stale.insert(page.projectId)
            }
        }
        return retained.isEmpty ? sessions : (sessions + retained).sortedForThreadList()
    }

    /// Replaces the range between `start` and the end of `result`.
    public mutating func apply(
        _ result: ThreadPageResult, after start: ThreadPageCursor, project: UUID, to sessions: [SessionSummary]
    ) -> [SessionSummary] {
        let end = result.cursor ?? start
        let received = Set(result.sessions.map(\.id))
        positions[project] = Position(cursor: end, remainingCount: result.remainingCount)
        stale.remove(project)
        let others = sessions.filter { session in
            guard !received.contains(session.id) else { return false }
            guard session.projectId == project, session.isInOpenPages, start.precedes(session) else { return true }
            // With nothing left on the Mac, every older thread is in this page.
            return result.remainingCount > 0 && end.precedes(session)
        }
        return (others + result.sessions).sortedForThreadList()
    }

    public mutating func remove(_ project: UUID) {
        positions[project] = nil
        stale.remove(project)
    }
}

extension [SessionSummary] {
    /// Pinned threads first, then the most recently updated.
    public func sortedForThreadList() -> [SessionSummary] {
        sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            return ThreadPageCursor($0).precedes($1)
        }
    }
}
