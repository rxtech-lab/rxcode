import Accelerate
import Foundation
import SwiftData
import NaturalLanguage
import RxCodeCore
import os

/// On-device semantic search across past chat threads. Embeds thread content
/// when the thread finalizes and stores L2-normalised vectors in SwiftData via
/// `ThreadStore`. Search scores persisted chunks on demand, retaining only
/// the best hit per thread, and groups the top results by project.
actor ThreadSearchService {

    // MARK: - Public types

    struct Hit: Sendable, Equatable {
        let threadId: String
        let projectId: UUID
        let score: Float
        let snippet: String
        let chunkIndex: Int
    }

    struct Group: Sendable, Equatable {
        let projectId: UUID
        let hits: [Hit]
    }

    struct DiagnosticStats: Sendable, Equatable {
        let threadCount: Int
        let chunkCount: Int
    }

    /// Literal substring match inside the currently-open thread. Distinct from
    /// `Hit` because we surface the matched message rather than a cosine-ranked
    /// chunk, and we keep the surrounding text window so the overlay can
    /// render a highlight.
    struct InThreadHit: Sendable, Equatable, Identifiable {
        let messageId: UUID
        let role: Role
        let snippet: String
        /// Range of the matched substring within `snippet`.
        let matchRange: Range<String.Index>
        let timestamp: Date
        var id: UUID { messageId }
    }

    // MARK: - Stored types

    struct Chunk: Sendable {
        let index: Int
        let projectId: UUID
        let text: String
        let vector: [Float]
    }

    // MARK: - State

    private let logger = Logger(subsystem: "com.claudework", category: "ThreadSearchService")
    private var reader: ThreadStoreReader?
    private var embedder: NLEmbedding?
    private var wordEmbedder: NLEmbedding?
    private var threadStore: ThreadStore?
    private var didStart = false

    /// Maximum characters per chunk. Sentence-embedding accepts longer input
    /// but quality degrades for very long passages.
    private let chunkSize = 480
    /// Backfill version sentinel. Bump when chunking or embedding model changes.
    private let backfillVersion = 2
    private let backfillKey = "com.idealapp.RxCode.searchIndex.backfillVersion"
    /// Session ids the backfill could not load (jsonl deleted, unreadable).
    /// Remembered so an interrupted backfill that re-runs on the next launch
    /// doesn't re-probe the same dead sessions every time.
    private let backfillUnloadableKey = "com.idealapp.RxCode.searchIndex.backfillUnloadable"
    private var workspaceDefaults = WorkspaceDefaults(workspaceID: AppWorkspace.personalID)

    init() {}

    private func embeddingCounts() async throws -> [String: Int] {
        guard let reader else { return [:] }
        return try await reader.embeddingCounts()
    }

    func diagnosticStats() async -> DiagnosticStats {
        let counts = (try? await embeddingCounts()) ?? [:]
        return DiagnosticStats(threadCount: counts.count, chunkCount: counts.values.reduce(0, +))
    }

    func setWorkspaceDefaults(_ defaults: WorkspaceDefaults) async {
        workspaceDefaults = defaults
    }

    // MARK: - Lifecycle

    /// Launch does not read any embedding blobs. Each workspace can have
    /// hundreds of thousands of vectors, even if the user never opens search.
    func start(threadStore: ThreadStore, reader: ThreadStoreReader) async {
        guard !didStart else {
            logger.info("start() called again — already initialised, ignoring")
            return
        }
        didStart = true
        self.threadStore = threadStore
        self.reader = reader
        embedder = NLEmbedding.sentenceEmbedding(for: .english)
        wordEmbedder = NLEmbedding.wordEmbedding(for: .english)
        logger.info("start(): sentenceEmbedder=\(self.embedder != nil), wordEmbedder=\(self.wordEmbedder != nil)")
        if embedder == nil && wordEmbedder == nil {
            logger.error("Both sentence and word embeddings unavailable; search disabled")
            return
        }
    }

    func restart(threadStore: ThreadStore, reader: ThreadStoreReader) async {
        didStart = false
        self.threadStore = nil
        await start(threadStore: threadStore, reader: reader)
    }

    func clearCachedIndex() {
        workspaceDefaults.set(nil as String?, for: backfillKey)
        workspaceDefaults.set([String](), for: backfillUnloadableKey)
    }

    // MARK: - Indexing

    /// Match by stored index because a failed embedding can leave gaps.
    static func updateChunks(
        previous: [Chunk], texts: [String], projectId: UUID, embed: (String) -> [Float]?
    ) -> (chunks: [Chunk], changed: [Chunk], removed: [Int]) {
        var old = Dictionary(previous.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        var chunks: [Chunk] = []
        var changed: [Chunk] = []
        for (i, text) in texts.enumerated() {
            let cached = old[i]
            let reusable = cached.flatMap { $0.text == text && !$0.vector.isEmpty ? $0 : nil }
            guard let vector = reusable?.vector ?? embed(text) else { continue }
            old.removeValue(forKey: i)
            let chunk = Chunk(index: i, projectId: projectId, text: text, vector: vector)
            chunks.append(chunk)
            if reusable?.projectId != projectId { changed.append(chunk) }
        }
        return (chunks, changed, Array(old.keys))
    }

    func indexThread(_ session: ChatSession) async {
        guard let store = threadStore else {
            logger.info("Skip index \(session.id, privacy: .public): threadStore not set (start() not called?)")
            return
        }
        guard embedder != nil || wordEmbedder != nil else {
            logger.info("Skip index \(session.id, privacy: .public): no embedder available")
            return
        }
        // Skip threads with no real content (placeholder rows, empty new chats).
        let texts = chunkTexts(for: session)
        guard !texts.isEmpty else {
            logger.info("Skip index \(session.id, privacy: .public): no chunkable content (messages=\(session.messages.count), title=\"\(session.title, privacy: .public)\")")
            await removeThread(id: session.id)
            return
        }

        // Read and update a single thread in one actor turn. Concurrent saves
        // must see the preceding edit, including any truncated tail.
        let context = ModelContext(store.container)
        let threadId = session.id
        let rows: [ThreadEmbeddingChunk]
        do {
            let owner = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.id == threadId })
            guard try context.fetchCount(owner) > 0 else { return }
            rows = try context.fetch(ThreadEmbeddingChunk.forThread(threadId))
        } catch {
            logger.error("Could not load thread embeddings: \(error.localizedDescription)")
            return
        }
        let previous = rows.map {
            Chunk(index: $0.chunkIndex, projectId: $0.projectId, text: $0.text, vector: $0.floatVector())
        }
        let (newChunks, changed, removed) = Self.updateChunks(
            previous: previous, texts: texts, projectId: session.projectId, embed: embed
        )
        let embedFailures = texts.count - newChunks.count
        if newChunks.isEmpty {
            logger.error("Failed to index \(session.id, privacy: .public): all \(texts.count) chunk(s) failed to embed")
            return
        }

        guard !changed.isEmpty || !removed.isEmpty else { return }
        let removedIndices = Set(removed)
        for row in rows where removedIndices.contains(row.chunkIndex) { context.delete(row) }
        for chunk in changed {
            context.insert(ThreadEmbeddingChunk(
                id: ThreadEmbeddingChunk.makeId(threadId: threadId, index: chunk.index),
                threadId: threadId, projectId: chunk.projectId, chunkIndex: chunk.index,
                text: chunk.text, vector: ThreadEmbeddingChunk.encode(chunk.vector), dim: chunk.vector.count
            ))
        }
        do { try context.save() }
        catch {
            logger.error("Could not save thread embeddings: \(error.localizedDescription)")
            return
        }
        logger.info("Indexed thread \(session.id, privacy: .public): \(newChunks.count) chunks (\(embedFailures) embed failures, \(session.messages.count) messages)")
    }

    /// Force a full reindex of every thread. Wipes
    /// persisted chunks, resets the backfill sentinel, and re-embeds everything.
    /// Reports progress via the optional callback so the UI can show a spinner.
    func reindexAll(
        loadAll: @MainActor @Sendable () -> [ChatSession.Summary],
        loadFull: @MainActor @Sendable (ChatSession.Summary) async -> ChatSession?,
        progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil
    ) async {
        guard let store = threadStore else {
            logger.error("Reindex aborted: threadStore not set")
            return
        }
        logger.info("Reindex starting: clearing index and embedding chunk store")
        await MainActor.run { store.deleteAllEmbeddingChunks() }
        workspaceDefaults.set(nil as String?, for: backfillKey)
        workspaceDefaults.set([String](), for: backfillUnloadableKey)

        let summaries = await MainActor.run { loadAll() }
        let total = summaries.count
        logger.info("Reindex: \(total) thread summaries to embed")
        var done = 0
        var loadFailed = 0
        for summary in summaries {
            if let full = await loadFull(summary) {
                await indexThread(full)
            } else {
                loadFailed += 1
                logger.debug("Reindex: failed to load full session \(summary.id, privacy: .public)")
            }
            done += 1
            progress?(done, total)
            if done % 8 == 0 { await Task.yield() }
        }
        workspaceDefaults.set(backfillVersion, for: backfillKey)
        logger.info("Reindex complete: processed=\(done), loadFailed=\(loadFailed), total=\(total)")
    }

    func removeThread(id: String) async {
        guard let store = threadStore else { return }
        await MainActor.run { store.deleteEmbeddingChunks(threadId: id) }
    }

    // MARK: - Search

    /// Return up to `limit` thread hits, grouped by project, sorted by descending score.
    func search(_ query: String, limit: Int = 50) async -> [Group] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0, let vector = embed(trimmed) else { return [] }
        return await search(vector: vector, limit: limit)
    }

    func search(vector: [Float], limit: Int) async -> [Group] {
        guard let reader, !vector.isEmpty, limit > 0 else { return [] }
        let bestByThread: [String: Hit]
        do {
            bestByThread = try await reader.scanEmbeddings(initial: [String: Hit]()) { best, row in
                let values = row.floatVector()
                guard !values.isEmpty else { return }
                let length = min(vector.count, values.count)
                let score = vDSP.dot(vector.prefix(length), values.prefix(length))
                if let prior = best[row.threadId],
                   prior.score > score || (prior.score == score && prior.chunkIndex <= row.chunkIndex) { return }
                best[row.threadId] = Hit(
                    threadId: row.threadId, projectId: row.projectId, score: score,
                    snippet: row.text, chunkIndex: row.chunkIndex
                )
            }
        } catch is CancellationError {
            return []
        } catch {
            logger.error("Could not search thread embeddings: \(error.localizedDescription)")
            return []
        }
        guard !Task.isCancelled else { return [] }
        let ranked = bestByThread.values.sorted { $0.score > $1.score }.prefix(limit)

        // Group by project, preserving rank order within each group and
        // ordering groups by their best score.
        var groups: [UUID: [Hit]] = [:]
        var groupOrder: [UUID] = []
        for hit in ranked {
            if groups[hit.projectId] == nil { groupOrder.append(hit.projectId) }
            groups[hit.projectId, default: []].append(hit)
        }
        return groupOrder.map { Group(projectId: $0, hits: groups[$0] ?? []) }
    }

    // MARK: - Backfill

    /// Index every thread that does not have any cached chunks yet. Honoured
    /// once per `backfillVersion` (bump the constant if the embedding/chunking
    /// strategy changes and old vectors should be discarded).
    func backfillIfNeeded(
        loadAll: @Sendable () async -> [ChatSession.Summary],
        loadFull: @MainActor @Sendable (ChatSession.Summary) async -> ChatSession?
    ) async {
        guard threadStore != nil else {
            logger.info("Backfill skipped: threadStore not set")
            return
        }
        let stored = workspaceDefaults.int(for: backfillKey, default: 0)
        guard stored < backfillVersion else {
            logger.info("Backfill skipped: already ran at version \(stored) (current=\(self.backfillVersion))")
            return
        }

        let summaries = await loadAll()
        // Indexed threads persist their chunks immediately, so a backfill that
        // was killed mid-run resumes where it left off: already-indexed threads
        // are skipped using metadata alone, without loading their vectors.
        let indexed: [String: Int]
        do { indexed = try await embeddingCounts() }
        catch {
            logger.error("Could not read backfill metadata: \(error.localizedDescription)")
            return
        }
        var unloadable = Set(workspaceDefaults.stringArray(for: backfillUnloadableKey))
        let liveIds = Set(summaries.map(\.id))
        unloadable.formIntersection(liveIds)
        logger.info("Backfill starting: \(summaries.count) thread summaries to evaluate (\(unloadable.count) known unloadable)")
        var done = 0
        var alreadyIndexed = 0
        var skippedUnloadable = 0
        var loadFailed = 0
        for summary in summaries {
            if indexed[summary.id] != nil {
                alreadyIndexed += 1
                continue
            }
            if unloadable.contains(summary.id) {
                skippedUnloadable += 1
                continue
            }
            guard let full = await loadFull(summary) else {
                loadFailed += 1
                unloadable.insert(summary.id)
                // Persist as we go so an interrupted run still remembers.
                workspaceDefaults.set(Array(unloadable), for: backfillUnloadableKey)
                logger.debug("Backfill: failed to load full session \(summary.id, privacy: .public)")
                continue
            }
            await indexThread(full)
            done += 1
            // Yield occasionally so we don't starve the cooperative pool.
            if done % 8 == 0 { await Task.yield() }
        }
        workspaceDefaults.set(Array(unloadable), for: backfillUnloadableKey)
        workspaceDefaults.set(backfillVersion, for: backfillKey)
        logger.info("Search backfill complete: indexed=\(done), alreadyIndexed=\(alreadyIndexed), skippedUnloadable=\(skippedUnloadable), loadFailed=\(loadFailed), total=\(summaries.count)")
    }

    // MARK: - Chunking

    /// Build the list of plain-text chunks to embed for a session. The first
    /// chunk is always the title so a title-only match still scores well; the
    /// rest are message text packed into ~`chunkSize`-character windows on
    /// message boundaries. Tool-call blocks are skipped — they're noisy and
    /// don't reflect the user's intent.
    private func chunkTexts(for session: ChatSession) -> [String] {
        var chunks: [String] = []
        let trimmedTitle = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty, trimmedTitle != ChatSession.defaultTitle {
            chunks.append(trimmedTitle)
        }

        var buffer = ""
        for message in session.messages {
            let raw = message.blocks.compactMap(\.text).joined(separator: " ")
            guard !raw.isEmpty else { continue }
            let cleaned = ChatSession.stripAttachmentMarkers(from: raw)
            guard !cleaned.isEmpty else { continue }

            let prefix = (message.role == .user) ? "User: " : "Assistant: "
            let piece = prefix + cleaned

            if buffer.isEmpty {
                buffer = piece
            } else if buffer.count + piece.count + 1 <= chunkSize {
                buffer += "\n" + piece
            } else {
                chunks.append(buffer)
                buffer = piece
            }

            // Hard-split overlong individual messages so we don't blow past the
            // window by an entire long assistant reply.
            while buffer.count > chunkSize {
                let cutIndex = buffer.index(buffer.startIndex, offsetBy: chunkSize)
                chunks.append(String(buffer[..<cutIndex]))
                buffer = String(buffer[cutIndex...])
            }
        }
        if !buffer.isEmpty { chunks.append(buffer) }

        // First-message-only threads: if the only chunk is the title, that's still useful.
        // If nothing at all, return empty so the caller skips indexing.
        return chunks
    }

    // MARK: - Embedding

    private func embed(_ text: String) -> [Float]? {
        SearchTextEmbedding.vector(for: text, sentence: embedder, word: wordEmbedder)
    }

    // MARK: - In-Thread Search

    /// Case-insensitive literal full-text search across the messages of an
    /// already-open thread. Produces one hit per matching message, in chat
    /// order, with a windowed snippet around the first match.
    nonisolated static func searchInThread(
        _ query: String,
        in messages: [ChatMessage],
        snippetRadius: Int = 60,
        limit: Int = 40
    ) -> [InThreadHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var hits: [InThreadHit] = []
        for message in messages {
            let raw = message.blocks.compactMap(\.text).joined(separator: " ")
            guard !raw.isEmpty else { continue }
            let cleaned = ChatSession.stripAttachmentMarkers(from: raw)
            guard !cleaned.isEmpty else { continue }

            guard let match = cleaned.range(of: trimmed, options: .caseInsensitive) else { continue }

            let (snippet, snippetRange) = makeSnippet(text: cleaned, match: match, radius: snippetRadius)
            hits.append(InThreadHit(
                messageId: message.id,
                role: message.role,
                snippet: snippet,
                matchRange: snippetRange,
                timestamp: message.timestamp
            ))
            if hits.count >= limit { break }
        }
        return hits
    }

    /// Build a `±radius` character window around `match` and return the snippet
    /// along with the matched range translated into the snippet's index space.
    /// Adds an ellipsis when either edge of the source string was clipped.
    private static func makeSnippet(
        text: String,
        match: Range<String.Index>,
        radius: Int
    ) -> (String, Range<String.Index>) {
        let lowerOffset = text.distance(from: text.startIndex, to: match.lowerBound)
        let upperOffset = text.distance(from: text.startIndex, to: match.upperBound)
        let total = text.count

        let startOffset = max(0, lowerOffset - radius)
        let endOffset = min(total, upperOffset + radius)
        let startIndex = text.index(text.startIndex, offsetBy: startOffset)
        let endIndex = text.index(text.startIndex, offsetBy: endOffset)

        var snippet = String(text[startIndex..<endIndex])
        var matchLowerInSnippet = lowerOffset - startOffset
        var matchUpperInSnippet = upperOffset - startOffset

        if startOffset > 0 {
            let prefix = "… "
            snippet = prefix + snippet
            matchLowerInSnippet += prefix.count
            matchUpperInSnippet += prefix.count
        }
        if endOffset < total {
            snippet += " …"
        }

        let lower = snippet.index(snippet.startIndex, offsetBy: matchLowerInSnippet)
        let upper = snippet.index(snippet.startIndex, offsetBy: matchUpperInSnippet)
        return (snippet, lower..<upper)
    }
}
