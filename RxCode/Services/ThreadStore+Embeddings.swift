import Foundation
import os
import SwiftData
import RxCodeCore

// MARK: - Thread Embedding Chunks

nonisolated extension ThreadEmbeddingChunk {
    /// Existing stores have a unique index on "threadId#chunkIndex", but no
    /// index on threadId. "$" immediately follows "#" in binary sort order.
    /// Check the owner too, since provider IDs may themselves contain "#".
    static func forThread(_ threadId: String) -> FetchDescriptor<ThreadEmbeddingChunk> {
        let lower = threadId + "#"
        let upper = threadId + "$"
        return FetchDescriptor(predicate: #Predicate {
            $0.id >= lower && $0.id < upper && $0.threadId == threadId
        }, sortBy: [SortDescriptor(\.id)])
    }
}

@MainActor
extension ThreadStore {
    func loadAllEmbeddingChunks() -> [ThreadEmbeddingChunk] {
        let descriptor = FetchDescriptor<ThreadEmbeddingChunk>()
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Embedding chunks belonging to projects that are no longer known. Backs
    /// the launch-time orphan sweep in `pruneOrphanThreads`.
    ///
    /// Two steps on purpose: the first fetch asks for `projectId` only, so the
    /// common "nothing to prune" case never pulls a vector blob off disk; the
    /// second materializes just the rows that have to be deleted.
    func fetchOrphanEmbeddingChunks(excludingProjectIds knownProjectIds: Set<UUID>) -> [ThreadEmbeddingChunk] {
        var projectsDescriptor = FetchDescriptor<ThreadEmbeddingChunk>()
        projectsDescriptor.propertiesToFetch = [\.projectId]
        let chunkProjectIds = Set(((try? context.fetch(projectsDescriptor)) ?? []).map(\.projectId))
        let orphanProjectIds = Array(chunkProjectIds.subtracting(knownProjectIds))
        guard !orphanProjectIds.isEmpty else { return [] }

        let descriptor = FetchDescriptor<ThreadEmbeddingChunk>(
            predicate: #Predicate { orphanProjectIds.contains($0.projectId) }
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    func loadEmbeddingChunks(threadId: String) -> [ThreadEmbeddingChunk] {
        var descriptor = ThreadEmbeddingChunk.forThread(threadId)
        descriptor.sortBy = [SortDescriptor(\.chunkIndex)]
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Move the derived index along with a provider ID change. If the
    /// destination already has an index, keep that complete set intact.
    func renameEmbeddingChunks(from oldID: String, to newID: String) {
        do {
            let rows = try context.fetch(ThreadEmbeddingChunk.forThread(oldID))
            guard !rows.isEmpty else { return }
            let hasDestination = try context.fetchCount(ThreadEmbeddingChunk.forThread(newID)) > 0
            for row in rows {
                if hasDestination {
                    context.delete(row)
                } else {
                    row.id = ThreadEmbeddingChunk.makeId(threadId: newID, index: row.chunkIndex)
                    row.threadId = newID
                }
            }
        } catch {
            logger.error("Could not move thread embeddings: \(error.localizedDescription)")
        }
    }

    func deleteEmbeddingChunks(threadId: String) {
        deleteEmbeddingChunkRows(threadId: threadId)
        save()
    }

    /// Wipe every persisted embedding chunk across all threads.
    func deleteAllEmbeddingChunks() {
        do {
            try context.delete(model: ThreadEmbeddingChunk.self)
            try context.save()
        } catch {
            logger.error("Could not clear thread embeddings: \(error.localizedDescription)")
        }
    }

    func deleteEmbeddingChunkRows(threadId: String) {
        let descriptor = ThreadEmbeddingChunk.forThread(threadId)
        let rows = (try? context.fetch(descriptor)) ?? []
        for row in rows { context.delete(row) }
    }
}
