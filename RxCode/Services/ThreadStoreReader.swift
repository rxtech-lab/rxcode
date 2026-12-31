import Foundation
import RxCodeChatKit
import RxCodeCore
import SwiftData
import os

// MARK: - ThreadStartupSnapshot

/// Everything the sidebar needs from the thread store at launch, as plain
/// values that can cross back to the main actor.
nonisolated struct ThreadStartupSnapshot: Sendable {
    var summaries: [ChatSession.Summary] = []
    var remoteConversationIDs: [String: UUID] = [:]
    var branches: [String: [String]] = [:]
    var reviewVerdicts: [String: Bool] = [:]
    var fileEditPresence: [String: ThreadFileEditPresence] = [:]
    var todoProgress: [String: ChatTodoProgress] = [:]
    var queues: [String: [QueuedMessage]] = [:]
}

// MARK: - ThreadStoreReader

/// Background reader over the thread store.
///
/// `ThreadStore` is main-actor bound, which is right for the writes the UI
/// drives. Launch, though, needs several whole-table reads whose results are pure
/// values — on a long-lived install that is a thousand threads and several
/// thousand file-edit rows of SQLite work, and on the main thread it holds up
/// the first frame.
///
/// Deliberately *not* a `@ModelActor`: that macro builds the `ModelContext` and
/// its serial executor inside the generated initializer, so a reader
/// constructed from `AppState.init` (which is `@MainActor`) can end up running
/// its fetches on the main executor — exactly what this type exists to avoid.
/// Instead each read runs in a detached task that makes, uses and discards its
/// own context there, so the work is off the main thread no matter where the
/// reader was created, and only plain values cross back.
nonisolated struct ThreadStoreReader: Sendable {
    private static let logger = Logger(subsystem: "com.claudework", category: "ThreadStoreReader")

    /// `ModelContainer` is `Sendable`; the per-read `ModelContext` never leaves
    /// the thread that created it.
    private let container: ModelContainer

    init(container: ModelContainer) {
        self.container = container
    }

    func unfinishedTranscript(sessionID: String) async -> Data? {
        await read { context in
            var query = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.id == sessionID })
            query.fetchLimit = 1
            guard let row = try? context.fetch(query).first, row.hasUnfinishedTurn == true else { return nil }
            return row.readableUnfinishedTranscript
        }
    }

    /// One background pass for every index the sidebar reads at launch.
    func loadStartupSnapshot() async -> ThreadStartupSnapshot {
        await read { context in
            let threads = Self.threads(in: context)
            return ThreadStartupSnapshot(
                summaries: threads.map { $0.toSummary() },
                remoteConversationIDs: threads.reduce(into: [:]) { ids, row in
                    if row.agentProviderRaw == AgentProvider.remote.rawValue,
                       let value = row.providerSessionIds[AgentProvider.remote.rawValue] {
                        ids[row.id] = UUID(uuidString: value)
                    }
                },
                branches: Self.threadBranches(for: threads, in: context),
                reviewVerdicts: Self.reviewVerdicts(in: context),
                fileEditPresence: ThreadStore.fileEditPresence(in: context),
                todoProgress: Self.todoProgress(in: context),
                queues: ThreadStore.queuesBySession(in: context)
            )
        }
    }

    /// Thread summaries alone, for callers that only need the sidebar list
    /// refreshed (e.g. after a launch-time prune removed orphan rows).
    func loadSummaries() async -> [ChatSession.Summary] {
        await read { Self.threads(in: $0).map { $0.toSummary() } }
    }

    /// The full mobile snapshot needs the persisted list, queue, and edit count
    /// for each session. Fetch them together off the UI thread.
    func loadMobileSessionData(excluding filters: [String: LegacyShellEditFilter] = [:]) async -> (
        todos: [String: TodoListSnapshot], queues: [String: [QueuedMessage]], fileEditCounts: [String: Int]
    ) {
        await read { context in
            var counts = ThreadStore.fileEditCountsBySession(in: context)
            for (sessionId, filter) in filters {
                counts[sessionId] = try? filter.visiblePaths(sessionId: sessionId, in: context).count
            }
            return (
                todos: ThreadStore.todoListsBySession(in: context),
                queues: ThreadStore.queuesBySession(in: context),
                fileEditCounts: counts
            )
        }
    }

    /// Load and decode one thread's visible edits for the change views.
    func loadThreadDiffPreview(
        sessionId: String, directory: String? = nil, excluding filter: LegacyShellEditFilter? = nil
    ) async -> [FileEditSummary] {
        let paths = await loadVisibleFileEditPaths(sessionId: sessionId, directory: directory, excluding: filter)
        guard !paths.isEmpty else { return [] }
        return await read { context in
            // Keep the original edit order and bound the number of SQL parameters.
            // Old shell detections can have thousands of ignored snapshots.
            var edits: [FileEditSummary] = []
            for start in stride(from: 0, to: paths.count, by: 500) {
                let batch = Array(paths[start..<min(start + 500, paths.count)])
                var descriptor = ThreadStore.fileEditsDescriptor(sessionId: sessionId)
                descriptor.predicate = #Predicate { $0.sessionId == sessionId && batch.contains($0.path) }
                let rows = (try? context.fetch(descriptor)) ?? []
                edits.append(contentsOf: rows.map { $0.toSummary() })
            }
            return edits
        }
    }

    func loadVisibleFileEditCount(
        sessionId: String, directory: String? = nil, excluding filter: LegacyShellEditFilter? = nil
    ) async -> Int {
        await loadVisibleFileEditPaths(sessionId: sessionId, directory: directory, excluding: filter).count
    }

    /// Check paths against the thread's checkout before loading any file contents.
    @concurrent func loadVisibleFileEditPaths(
        sessionId: String, directory: String?, excluding filter: LegacyShellEditFilter? = nil
    ) async -> [String] {
        let paths = await read { context in
            if let filter {
                if let visible = filter.visiblePaths {
                    guard !visible.isEmpty else { return [String]() }
                    var descriptor = ThreadStore.fileEditsDescriptor(sessionId: sessionId, paths: visible)
                    descriptor.propertiesToFetch = [\.path]
                    let rows = (try? context.fetch(descriptor)) ?? []
                    return rows.map(\.path).filter { visible.contains($0) && !PlanLogic.isPlanFilePath($0) }
                }
                let rows = (try? context.fetch(ThreadStore.fileEditsDescriptor(sessionId: sessionId))) ?? []
                return rows.filter { !filter.excludes($0) && !PlanLogic.isPlanFilePath($0.path) }.map(\.path)
            }
            var descriptor = ThreadStore.fileEditsDescriptor(sessionId: sessionId)
            descriptor.propertiesToFetch = [\.path]
            let rows = (try? context.fetch(descriptor)) ?? []
            return rows.map(\.path).filter { !PlanLogic.isPlanFilePath($0) }
        }
        guard let directory, !directory.isEmpty, !paths.isEmpty else { return paths }
        let ignored = await GitHelper.ignoredChangePaths(Set(paths), at: directory)
        return paths.filter { !ignored.contains($0) }
    }

    /// Checkouts recorded at turn start, plus older branch observations from briefings.
    func loadThreadBranches() async -> [String: [String]] {
        await read { context in
            var checkouts = FetchDescriptor<ChatThread>(predicate: #Predicate {
                $0.checkoutBranch != nil || $0.worktreeBranch != nil
            })
            checkouts.propertiesToFetch = [\.id, \.checkoutBranch, \.worktreeBranch]
            return Self.threadBranches(for: (try? context.fetch(checkouts)) ?? [], in: context)
        }
    }

    /// Runs `body` on the cooperative pool against a context of this reader's
    /// own, and hands back the (`Sendable`) result.
    ///
    /// Every read above goes through here, so a test that asserts this lands
    /// off the main thread covers all of them.
    func read<T: Sendable>(
        priority: _Concurrency.TaskPriority = .userInitiated, _ body: @escaping @Sendable (ModelContext) -> T
    ) async -> T {
        let container = container
        return await Task.detached(priority: priority) {
            assert(!Thread.isMainThread, "ThreadStoreReader reads must not run on the main thread")
            return body(ModelContext(container))
        }.value
    }

    // MARK: - Fetches

    private static func threadBranches(for threads: [ChatThread], in context: ModelContext) -> [String: [String]] {
        var summaries = FetchDescriptor<ThreadSummaryRecord>()
        summaries.propertiesToFetch = [\.sessionId, \.branch]

        var branches: [String: [String]] = [:]
        for row in (try? context.fetch(summaries)) ?? [] {
            guard !row.branch.isEmpty, row.branch != "unknown",
                  branches[row.sessionId]?.contains(row.branch) != true else { continue }
            branches[row.sessionId, default: []].append(row.branch)
        }
        for thread in threads {
            if let worktree = thread.worktreeBranch {
                branches[thread.id] = [worktree]
            } else if let checkout = thread.checkoutBranch {
                let older = branches[thread.id] ?? []
                branches[thread.id] = [checkout] + older.filter { $0 != checkout }
            }
        }
        return branches
    }

    private static func threads(in context: ModelContext) -> [ChatThread] {
        let descriptor = FetchDescriptor<ChatThread>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        do {
            return try context.fetch(descriptor)
        } catch {
            logger.error("Summary fetch failed: \(error.localizedDescription)")
            return []
        }
    }

    /// Mirrors `ThreadStore.loadReviewVerdicts()`: keyed by both the thread's
    /// local id and its CLI session id so either lookup hits.
    private static func reviewVerdicts(in context: ModelContext) -> [String: Bool] {
        let descriptor = FetchDescriptor<ChatThread>(
            predicate: #Predicate { $0.reviewPassed != nil }
        )
        let rows = (try? context.fetch(descriptor)) ?? []
        var map: [String: Bool] = [:]
        for row in rows {
            guard let passed = row.reviewPassed else { continue }
            map[row.id] = passed
            if let cli = row.cliSessionId { map[cli] = passed }
        }
        return map
    }

    /// Counts only, never `itemsData` — the sidebar's progress ring needs
    /// numbers, not the encoded item list.
    private static func todoProgress(in context: ModelContext) -> [String: ChatTodoProgress] {
        var descriptor = FetchDescriptor<TodoSnapshot>()
        descriptor.propertiesToFetch = [\.sessionId, \.done, \.total, \.inProgress, \.updatedAt]
        let rows = (try? context.fetch(descriptor)) ?? []
        return rows.reduce(into: [:]) { result, row in
            result[row.sessionId] = ChatTodoProgress(
                done: row.done,
                total: row.total,
                inProgress: row.inProgress > 0,
                updatedAt: row.updatedAt
            )
        }
    }

    private static func threadIDs(in context: ModelContext) throws -> [String] {
        var threads = FetchDescriptor<ChatThread>()
        threads.propertiesToFetch = [\.id]
        return try context.fetch(threads).map(\.id)
    }

    @concurrent
    func embeddingCounts() async throws -> [String: Int] {
        let context = ModelContext(container)
        var counts: [String: Int] = [:]
        for id in try Self.threadIDs(in: context) {
            try Task.checkCancellation()
            let count = try autoreleasepool { try context.fetchCount(ThreadEmbeddingChunk.forThread(id)) }
            if count > 0 { counts[id] = count }
        }
        return counts
    }

    /// Only fetch chunks with an existing owner. Old provider IDs must not
    /// consume memory or displace live hits. Drain temporary blobs each page.
    @concurrent
    func scanEmbeddings<Result: Sendable>(
        initial: Result, visit: @Sendable (inout Result, ThreadEmbeddingChunk) -> Void
    ) async throws -> Result {
        try Task.checkCancellation()
        let context = ModelContext(container)
        var result = initial
        let pageSize = 512
        for id in try Self.threadIDs(in: context) {
            var request = ThreadEmbeddingChunk.forThread(id)
            request.fetchLimit = pageSize
            var offset = 0
            while true {
                try Task.checkCancellation()
                request.fetchOffset = offset
                let count = try autoreleasepool {
                    let rows = try context.fetch(request)
                    for row in rows { visit(&result, row) }
                    return rows.count
                }
                if count < pageSize { break }
                offset += count
            }
        }
        return result
    }
}
