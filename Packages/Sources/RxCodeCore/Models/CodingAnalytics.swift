import Foundation

public enum CodingSessionRating: String, Codable, CaseIterable, Sendable {
    case good, neutral, bad
}

public struct CodingAnalyticsSession: Codable, Sendable, Identifiable {
    public struct ModelSelection: Codable, Sendable, Equatable {
        public var turnID: UUID
        public var provider: String
        public var acpClientID: String?
        public var model: String?
        public var selectedAt: Date
    }

    public struct Turn: Codable, Sendable, Identifiable, Equatable {
        public var id: UUID
        public var prompts: [String]
        public var startedAt: Date
        public var endedAt: Date?
        public var recordingStopped: Bool?
        public var inputTokens: Int?
        public var outputTokens: Int?
        public var cacheCreationTokens: Int?
        public var cacheReadTokens: Int?
        public var usageLimits: [CodingUsageLimitSnapshot]?
        public var usageSamples: Int = 0
    }

    public var id: String
    public var projectID: UUID
    public var startedAt: Date
    public var endedAt: Date?
    public var models: [ModelSelection] = []
    public var turns: [Turn] = []
    public var rating: CodingSessionRating?

    /// Archive-relative path of the chat history for the session at `index` in an export.
    /// Numeric names prevent session IDs from becoming filesystem paths.
    public static func historyFilePath(index: Int) -> String {
        "sessions/" + String(format: "%06d.json", index + 1)
    }

    /// Elapsed time across the recorded conversation, including time between turns.
    public var elapsedSeconds: Double? { endedAt.map { max(0, $0.timeIntervalSince(startedAt)) } }
    public var activeSeconds: Double {
        turns.reduce(0) { $0 + max(0, ($1.endedAt ?? $1.startedAt).timeIntervalSince($1.startedAt)) }
    }
    public var totalReportedTokens: Int? {
        guard turns.contains(where: { $0.usageSamples > 0 }) else { return nil }
        return turns.reduce(0) {
            $0 + ($1.inputTokens ?? 0) + ($1.outputTokens ?? 0)
                + ($1.cacheCreationTokens ?? 0) + ($1.cacheReadTokens ?? 0)
        }
    }
}

/// Separate, local-only data store. Deletion also invalidates in-flight turns:
/// late result events cannot recreate deleted records.
public actor CodingAnalyticsStore {
    private struct ExportSession: Encodable {
        let session: CodingAnalyticsSession
        let historyFile: String
        private enum Metrics: String, CodingKey { case historyFile, elapsedSeconds, activeSeconds, totalReportedTokens }
        func encode(to encoder: any Encoder) throws {
            try session.encode(to: encoder)
            var metrics = encoder.container(keyedBy: Metrics.self)
            try metrics.encode(historyFile, forKey: .historyFile)
            try metrics.encodeIfPresent(session.elapsedSeconds, forKey: .elapsedSeconds)
            try metrics.encode(session.activeSeconds, forKey: .activeSeconds)
            try metrics.encodeIfPresent(session.totalReportedTokens, forKey: .totalReportedTokens)
        }
    }

    private struct Export: Encodable {
        var schemaVersion = 1
        var exportedAt: Date
        var sessions: [ExportSession]
    }

    /// A turn typically changes just one session. Keep the original JSON array
    /// as a snapshot and atomically replace only the small set of changes.
    private struct Changes: Codable {
        struct Prefix: Codable {
            let turns: Int
            let models: Int
        }

        let updated: [CodingAnalyticsSession]
        let removed: Set<String>
        // Missing in the original changes file, where every update was a full session.
        let prefixes: [String: Prefix]?

        private static func commonCount<T: Equatable>(_ original: [T], _ current: [T]) -> Int {
            var count = 0
            while count < original.count, count < current.count, original[count] == current[count] { count += 1 }
            return count
        }

        init(records: [CodingAnalyticsSession], dirty: Set<String>, baseline: [String: CodingAnalyticsSession]) {
            var prefixes = [String: Prefix]()
            updated = records.filter { dirty.contains($0.id) }.map { session in
                guard let original = baseline[session.id] else { return session }
                // Threads can span thousands of turns. Reuse the persisted
                // prefix even if a redirect or late event edits an earlier turn.
                let turns = Self.commonCount(original.turns, session.turns)
                let models = Self.commonCount(original.models, session.models)
                guard turns > 0 || models > 0 else { return session }
                prefixes[session.id] = Prefix(turns: turns, models: models)
                var tail = session
                tail.turns = Array(session.turns.dropFirst(turns))
                tail.models = Array(session.models.dropFirst(models))
                return tail
            }
            self.prefixes = prefixes
            removed = dirty.subtracting(updated.map(\.id))
        }

        func applying(to snapshot: [CodingAnalyticsSession]) throws -> [CodingAnalyticsSession] {
            var pending = Dictionary(updated.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            var result = snapshot.filter { !removed.contains($0.id) }
            for index in result.indices {
                guard var replacement = pending.removeValue(forKey: result[index].id) else { continue }
                if let prefix = prefixes?[replacement.id] {
                    let base = result[index]
                    guard (0...base.turns.count).contains(prefix.turns), (0...base.models.count).contains(prefix.models)
                    else { throw CocoaError(.fileReadCorruptFile) }
                    replacement.turns.insert(contentsOf: base.turns.prefix(prefix.turns), at: 0)
                    replacement.models.insert(contentsOf: base.models.prefix(prefix.models), at: 0)
                }
                result[index] = replacement
            }
            guard pending.keys.allSatisfy({ prefixes?[$0] == nil }) else { throw CocoaError(.fileReadCorruptFile) }
            result.append(contentsOf: updated.filter { pending[$0.id] != nil })
            return result
        }
    }

    private let url: URL
    private var changesURL: URL { url.appendingPathExtension("changes") }
    private var sessions: [CodingAnalyticsSession]?
    private var baseline = [String: CodingAnalyticsSession]()
    private var changedIDs = Set<String>()
    private var changesSize = 0
    private var snapshotSize = 0
    private let compactAfterBytes = 512 * 1024

    public init(url: URL) { self.url = url }

    private func load() throws -> [CodingAnalyticsSession] {
        if let sessions { return sessions }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let snapshot = try Data(contentsOf: url)
        var decoded = try JSONDecoder().decode([CodingAnalyticsSession].self, from: snapshot)
        baseline = Dictionary(decoded.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        snapshotSize = snapshot.count
        if FileManager.default.fileExists(atPath: changesURL.path) {
            let data = try Data(contentsOf: changesURL)
            let changes = try JSONDecoder().decode(Changes.self, from: data)
            decoded = try changes.applying(to: decoded)
            changedIDs = changes.removed.union(changes.updated.map(\.id))
            // Give legacy files one incremental save before evaluating compaction.
            changesSize = changes.prefixes == nil ? 0 : data.count
        }
        sessions = decoded
        return decoded
    }

    private func save(_ records: [CodingAnalyticsSession], changed ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        let fm = FileManager.default
        let encoder = JSONEncoder()
        // Small histories fit in one write without any change tracking.
        if snapshotSize < 64 * 1024 && changedIDs.isEmpty {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: changesURL.path) { try fm.removeItem(at: changesURL) }
            let data = try encoder.encode(records)
            try data.write(to: url, options: .atomic)
            baseline = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            snapshotSize = data.count
            changedIDs = []
            changesSize = 0
        } else {
            // Compact the last committed state before the next edit. Replaying
            // the same changes after a crash between these writes is idempotent.
            if changesSize >= compactAfterBytes, changedIDs.count > 1, let sessions {
                let snapshot = try encoder.encode(sessions)
                try snapshot.write(to: url, options: .atomic)
                snapshotSize = snapshot.count
                try fm.removeItem(at: changesURL)
                baseline = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                changedIDs = []
                changesSize = 0
            }
            let dirty = changedIDs.union(ids)
            let changes = Changes(records: records, dirty: dirty, baseline: baseline)
            let data = try encoder.encode(changes)
            try data.write(to: changesURL, options: .atomic)
            changedIDs = dirty
            changesSize = data.count
        }
        sessions = records
    }

    public func begin(threadID: String, projectID: UUID, turnID: UUID, prompt: String?,
                      provider: String, clientID: String?, model: String?, usageLimits: CodingUsageLimitSnapshot? = nil, now: Date = .now) throws {
        var records = try load()
        let index = records.firstIndex { $0.id == threadID } ?? records.count
        if index == records.count {
            guard prompt != nil else { return }
            records.append(.init(id: threadID, projectID: projectID, startedAt: now))
        }
        guard !records[index].turns.contains(where: { $0.id == turnID }) else { return }
        records[index].endedAt = nil
        records[index].turns.append(.init(id: turnID, prompts: prompt.map { [$0] } ?? [], startedAt: now, usageLimits: usageLimits.map { [$0] }))
        records[index].models.append(.init(turnID: turnID, provider: provider, acpClientID: clientID, model: model, selectedAt: now))
        try save(records, changed: [records[index].id])
    }

    public func update(turnID: UUID, prompt: String? = nil, model: String? = nil,
                       usage: UsageInfo? = nil, usageLimits: CodingUsageLimitSnapshot? = nil, now: Date = .now) throws {
        var records = try load()
        guard let index = records.firstIndex(where: { $0.turns.contains { $0.id == turnID } }),
              let turn = records[index].turns.firstIndex(where: { $0.id == turnID }) else { return }
        let last = records[index].models.last { $0.turnID == turnID }
        let modelChanged = model != nil && last?.model != model
        guard prompt != nil || usage != nil || modelChanged || usageLimits != nil else { return }
        if let prompt { records[index].turns[turn].prompts.append(prompt) }
        if modelChanged, let model, let last {
            records[index].models.append(.init(turnID: turnID, provider: last.provider, acpClientID: last.acpClientID,
                                               model: model, selectedAt: now))
        }
        if let usageLimits {
            records[index].turns[turn].usageLimits = (records[index].turns[turn].usageLimits ?? []) + [usageLimits]
        }
        if let usage {
            records[index].turns[turn].usageSamples += 1
            records[index].turns[turn].inputTokens = (records[index].turns[turn].inputTokens ?? 0) + usage.inputTokens
            records[index].turns[turn].outputTokens = (records[index].turns[turn].outputTokens ?? 0) + usage.outputTokens
            records[index].turns[turn].cacheCreationTokens = (records[index].turns[turn].cacheCreationTokens ?? 0) + usage.cacheCreationInputTokens
            records[index].turns[turn].cacheReadTokens = (records[index].turns[turn].cacheReadTokens ?? 0) + usage.cacheReadInputTokens
        }
        try save(records, changed: [records[index].id])
    }

    public func finish(turnID: UUID, threadID: String, usageLimits: CodingUsageLimitSnapshot? = nil, now: Date = .now) throws {
        var records = try load()
        guard let index = records.firstIndex(where: { $0.turns.contains { $0.id == turnID } }),
              let turn = records[index].turns.firstIndex(where: { $0.id == turnID }) else { return }
        if records[index].id != threadID {
            try redirect(from: records[index].id, to: threadID)
            try finish(turnID: turnID, threadID: threadID, usageLimits: usageLimits, now: now)
            return
        }
        if let usageLimits {
            records[index].turns[turn].usageLimits = (records[index].turns[turn].usageLimits ?? []) + [usageLimits]
        }
        records[index].turns[turn].endedAt = now
        records[index].endedAt = records[index].turns.allSatisfy { $0.endedAt != nil }
            ? records[index].turns.compactMap(\.endedAt).max() : nil
        try save(records, changed: [records[index].id])
    }

    public func stopRecording(turnIDs: Set<UUID>, now: Date) throws {
        guard !turnIDs.isEmpty else { return }
        var records = try load()
        var stopped = Set<String>()
        for index in records.indices {
            for turn in records[index].turns.indices where turnIDs.contains(records[index].turns[turn].id) {
                stopped.insert(records[index].id)
                records[index].turns[turn].endedAt = now
                records[index].turns[turn].recordingStopped = true
            }
            guard stopped.contains(records[index].id) else { continue }
            records[index].endedAt = records[index].turns.allSatisfy { $0.endedAt != nil }
                ? records[index].turns.compactMap(\.endedAt).max() : nil
        }
        try save(records, changed: stopped)
    }

    public func redirect(from oldID: String, to newID: String) throws {
        guard oldID != newID else { return }
        var records = try load()
        guard let old = records.firstIndex(where: { $0.id == oldID }) else { return }
        var moved = records.remove(at: old)
        moved.id = newID
        if let existing = records.firstIndex(where: { $0.id == newID }) {
            let previous = records.remove(at: existing)
            moved.startedAt = min(moved.startedAt, previous.startedAt)
            moved.turns = (previous.turns + moved.turns).sorted { $0.startedAt < $1.startedAt }
            moved.models = (previous.models + moved.models).sorted { $0.selectedAt < $1.selectedAt }
            moved.rating = moved.rating ?? previous.rating
        }
        moved.endedAt = moved.turns.allSatisfy { $0.endedAt != nil } ? moved.turns.compactMap(\.endedAt).max() : nil
        records.append(moved)
        try save(records, changed: [oldID, newID])
    }

    public func session(_ id: String) throws -> CodingAnalyticsSession? {
        try load().first { $0.id == id }
    }

    public func rate(threadID: String, rating: CodingSessionRating?) throws {
        var records = try load()
        guard let index = records.firstIndex(where: { $0.id == threadID }) else { return }
        records[index].rating = rating
        try save(records, changed: [threadID])
    }

    public func deleteAll() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        sessions = []
        baseline = [:]
        snapshotSize = 0
        changedIDs = []
        changesSize = 0
        if FileManager.default.fileExists(atPath: changesURL.path) { try FileManager.default.removeItem(at: changesURL) }
    }

    public func exportSnapshot() throws -> (analytics: Data, sessions: [CodingAnalyticsSession]) {
        (try export(), try load())
    }

    public func export() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Export(exportedAt: .now, sessions: load().enumerated().map {
            ExportSession(session: $1, historyFile: CodingAnalyticsSession.historyFilePath(index: $0))
        }))
    }
}
