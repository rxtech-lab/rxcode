import Foundation
import RxCodeCore
import SwiftData

nonisolated struct ThreadCompressionResult: Sendable {
    var compressed = 0
    var removed = 0
    var skipped = 0
    var bytesSaved: Int64 = 0
}

private nonisolated struct ThreadIdentity: Hashable {
    let project: UUID
    let created: Int64

    init(_ summary: ChatSession.Summary) {
        project = summary.projectId
        // The JSON date strategy stores seconds, while SwiftData keeps fractions.
        created = Int64(summary.createdAt.timeIntervalSince1970.rounded(.down))
    }
}

private nonisolated final class TranscriptFile {
    let url: URL
    let inode: UInt64
    let data: Data
    let document: SessionDocument

    init(_ url: URL) throws {
        self.url = url
        guard let number = Self.fileNumber(url) else { throw CocoaError(.fileReadUnknown) }
        inode = number
        data = try Data(contentsOf: url, options: .mappedIfSafe)
        document = try SessionDocument.decoder().decode(SessionDocument.self, from: data)
        guard document.session.id == url.deletingPathExtension().lastPathComponent else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private static func fileNumber(_ url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        return attributes[.systemFileNumber] as? UInt64
    }

    // All transcript saves replace the file atomically, including during an actor suspension.
    var unchanged: Bool { Self.fileNumber(url) == inode }

    // Codable drops unknown fields. Check the original message dictionaries as
    // well, so a newer client's data cannot disappear during duplicate removal.
    private lazy var rawSession = try? JSONSerialization.jsonObject(with: document.originalJSON ?? data) as? [String: Any]

    func isSuperseded(by target: TranscriptFile, promoted: Bool = false) -> Bool {
        let old = document.session
        let newer = target.document.session
        guard old.id != newer.id, old.origin != .cliBacked, newer.origin != .cliBacked,
              old.projectId == newer.projectId, old.createdAt == newer.createdAt,
              old.updatedAt <= newer.updatedAt, !old.messages.isEmpty,
              newer.messages.starts(with: old.messages),
              var source = rawSession, var destination = target.rawSession,
              let oldMessages = source.removeValue(forKey: "messages") as? [NSDictionary],
              let newMessages = destination.removeValue(forKey: "messages") as? [NSDictionary],
              newMessages.starts(with: oldMessages) else { return false }
        // Explicit promotions may also update the title, model or other settings.
        // For historical files require the remaining metadata to match too.
        if promoted { return true }
        for key in ["id", "updatedAt"] {
            source.removeValue(forKey: key)
            destination.removeValue(forKey: key)
        }
        return NSDictionary(dictionary: source).isEqual(to: destination)
    }
}

extension PersistenceService {
    /// Only explicit ID promotions reach here. Compare the persisted versions so
    /// fractional timestamps in memory do not prevent an otherwise exact match.
    func removeSupersededTranscripts(_ ids: Set<String>, afterSaving destination: URL) {
        let directory = destination.deletingLastPathComponent()
        let sources = ids.map { sessionURL(sessionId: $0) }.filter {
            $0.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL
                && $0 != destination && FileManager.default.fileExists(atPath: $0.path)
        }
        guard !sources.isEmpty,
              let saved = try? TranscriptFile(destination) else { return }
        for source in sources {
            guard let old = try? TranscriptFile(source), old.isSuperseded(by: saved, promoted: true), old.unchanged, saved.unchanged else { continue }
            try? FileManager.default.removeItem(at: source)
        }
    }

    /// Process one file at a time on the same actor that saves and deletes sessions.
    /// A missing index entry by itself is never a reason to discard a transcript.
    func compressThreads(
        progress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> ThreadCompressionResult {
        let directory = baseURL.appendingPathComponent("sessions", isDirectory: true)
        var result = ThreadCompressionResult()
        guard FileManager.default.fileExists(atPath: directory.path) else { return result }
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileReadNoPermission)
        }
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ).filter { $0.pathExtension == "json" }
        let summaries = await threadReader?.loadSummaries() ?? []
        let indexed = Set(summaries.map(\.id))
        let protected = Set(summaries.filter { $0.hasUnfinishedTurn == true || $0.origin == .cliBacked }.map(\.id))
        let candidates = Dictionary(grouping: summaries.filter { !protected.contains($0.id) }, by: ThreadIdentity.init)
        // Rotating native IDs can leave thousands of snapshots of one long thread.
        var lastTarget: TranscriptFile?
        for (index, url) in files.enumerated() {
            try Task.checkCancellation()
            await progress(index, files.count)
            try Task.checkCancellation()
            let id = url.deletingPathExtension().lastPathComponent
            if protected.contains(id) { result.skipped += 1; continue }
            do {
                let file = try TranscriptFile(url)
                let session = file.document.session
                guard session.origin != .cliBacked, !session.messages.contains(where: \.isStreaming) else {
                    result.skipped += 1
                    continue
                }
                if !indexed.contains(id), let threadReader,
                   let matches = candidates[ThreadIdentity(session.summary)],
                   let target = verifiedReplacement(for: file, candidates: matches, cached: &lastTarget),
                   await threadReader.canRemoveSnapshot(id, replacedBy: target.document.session.id),
                   target.unchanged, file.unchanged {
                    try FileManager.default.removeItem(at: url)
                    result.removed += 1
                    result.bytesSaved += Int64(file.data.count)
                    continue
                }
                guard file.document.originalJSON == nil,
                      let smaller = try SessionDocument.compressed(file.data, summary: session.summary) else { continue }
                let restored = try SessionDocument.decoder().decode(SessionDocument.self, from: smaller)
                guard restored.originalJSON == file.data, file.unchanged else {
                    result.skipped += 1
                    continue
                }
                try smaller.write(to: url, options: .atomic)
                result.compressed += 1
                result.bytesSaved += Int64(file.data.count - smaller.count)
            } catch {
                result.skipped += 1
            }
        }
        await progress(files.count, files.count)
        return result
    }

    private func verifiedReplacement(
        for file: TranscriptFile, candidates: [ChatSession.Summary], cached: inout TranscriptFile?
    ) -> TranscriptFile? {
        for summary in candidates {
            let url = sessionURL(sessionId: summary.id)
            guard url.lastPathComponent == summary.id + ".json" else { continue }
            if cached?.url != url || cached?.unchanged != true {
                cached = try? TranscriptFile(url)
            }
            if let cached, file.isSuperseded(by: cached) { return cached }
        }
        return nil
    }
}

private extension ThreadStoreReader {
    func canRemoveSnapshot(_ old: String, replacedBy current: String) async -> Bool {
        await read(priority: .utility) { context in
            let query = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.id == old || $0.id == current })
            guard let rows = try? context.fetch(query), rows.count == 1,
                  let row = rows.first, row.id == current, row.hasUnfinishedTurn != true else { return false }
            return row.toSummary().origin != .cliBacked
        }
    }
}
