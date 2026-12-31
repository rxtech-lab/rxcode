import Foundation
import RxCodeCore

/// The thread row identifies a journal even if the provider renames the thread.
/// Completed messages already stored in a session file stay in that file.
nonisolated struct TurnCheckpoint: Codable, Sendable {
    let journalID: UUID
    let sessionID: String
    let origin: SessionOrigin
    let prefixCount: Int
    let lastSavedID: UUID?

    private static let header = Data("RxCodeCheckpoint2\n".utf8)
    private static let compressed = Data("RxCodeCheckpoint1\n".utf8)

    func reference() throws -> Data {
        try Self.header + JSONEncoder().encode(self)
    }

    static func reference(in data: Data?) -> TurnCheckpoint? {
        guard let data, data.starts(with: header) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data.dropFirst(header.count))
    }

    func url(in root: URL) -> URL {
        root.appendingPathComponent("turn-recovery", isDirectory: true)
            .appendingPathComponent(journalID.uuidString)
    }

    /// Compare once before dispatch. A previous crash, edit or provider switch
    /// can leave messages in memory which have never reached the session file.
    @concurrent
    static func prepare(
        summary: ChatSession.Summary, messages: [ChatMessage], cwd: String,
        persistence: any AppStatePersistenceService, root: URL
    ) async -> Writer {
        var source = summary
        source.hasUnfinishedTurn = false
        var count = 0
        if messages.count > 1, let saved = await persistence.loadFullSession(summary: source, cwd: cwd) {
            for (live, stored) in zip(messages, saved.messages) {
                if source.origin == .cliBacked {
                    // CLI JSONL creates new UUIDs on every read.
                    guard live.role == stored.role, live.content == stored.content, live.toolCalls == stored.toolCalls else { break }
                } else {
                    guard live.id == stored.id, live.blocks == stored.blocks,
                          live.attachmentPaths == stored.attachmentPaths, live.isError == stored.isError else { break }
                }
                count += 1
            }
        }
        let checkpoint = Self(journalID: UUID(), sessionID: source.id, origin: source.origin,
                              prefixCount: count, lastSavedID: count > 0 && source.origin != .cliBacked ? messages[count - 1].id : nil)
        return Writer(checkpoint, root: root)
    }

    private struct Patch: Codable {
        let count: Int
        let changed: [Int: ChatMessage]

        func frame() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let json = try encoder.encode(self)
            var payload = json
            if json.count >= 16_384, let data = try? (json as NSData).compressed(using: .lzfse) as Data,
               data.count + compressed.count < json.count {
                payload = compressed + data
            }
            var size = UInt64(payload.count).littleEndian
            return withUnsafeBytes(of: &size) { Data($0) } + payload
        }
    }

    /// Serialize competing periodic and forced flushes. Only new or edited
    /// messages incur writes, even when a prior tool returned megabytes.
    actor Writer {
        let checkpoint: TurnCheckpoint
        private let url: URL
        private var previous: [ChatMessage]?
        private var latestRevision = 0

        init(_ checkpoint: TurnCheckpoint, root: URL) {
            self.checkpoint = checkpoint
            url = checkpoint.url(in: root)
        }

        func append(_ messages: [ChatMessage], revision: Int) throws {
            guard revision > latestRevision else { return }
            latestRevision = revision
            let tail = Array(messages.dropFirst(checkpoint.prefixCount))
            var changed = [Int: ChatMessage]()
            for (index, message) in tail.enumerated() {
                if let previous, index < previous.count, previous[index] == message { continue }
                changed[index] = message
            }
            guard !changed.isEmpty || previous?.count != tail.count else { return }
            let frame = try Patch(count: tail.count, changed: changed).frame()
            if previous == nil {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try frame.write(to: url, options: .atomic)
            } else {
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                let offset = try file.seekToEnd()
                do { try file.write(contentsOf: frame) }
                catch {
                    try? file.truncate(atOffset: offset)
                    throw error
                }
            }
            previous = tail
        }
    }

    private static func unpack(_ data: Data) throws -> Data {
        guard data.starts(with: compressed) else { return data }
        return try (data.dropFirst(compressed.count) as NSData).decompressed(using: .lzfse) as Data
    }

    static func legacyMessages(_ data: Data) throws -> [ChatMessage] {
        try JSONDecoder().decode([ChatMessage].self, from: unpack(data))
    }

    /// Ignore a torn final append. Each frame is applied only after decoding
    /// and checking all of its indices, so the previous checkpoint survives.
    func readTail(in root: URL) throws -> [ChatMessage] {
        let data = try Data(contentsOf: url(in: root), options: .mappedIfSafe)
        var offset = 0
        var tail = [ChatMessage]()
        let decoder = JSONDecoder()
        while data.count - offset >= 8 {
            let size = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
            guard size <= UInt64(data.count - offset - 8) else { break }
            let end = offset + 8 + Int(size)
            guard let patch = try? decoder.decode(Patch.self, from: Self.unpack(data.subdata(in: (offset + 8)..<end))),
                  patch.count >= 0, patch.changed.keys.allSatisfy({ (0..<patch.count).contains($0) }),
                  patch.count <= tail.count + patch.changed.count else { break }
            let kept = min(tail.count, patch.count)
            guard (kept..<patch.count).allSatisfy({ patch.changed[$0] != nil }) else { break }
            tail.removeLast(tail.count - kept)
            for (index, message) in patch.changed where index < kept { tail[index] = message }
            tail.append(contentsOf: (kept..<patch.count).compactMap { patch.changed[$0] })
            offset = end
        }
        guard offset > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return tail
    }
}

/// Keep the summary readable without inflating the transcript. The payload is the
/// original JSON, including tool calls and fields unknown to this app version.
nonisolated struct SessionDocument: Decodable {
    let session: ChatSession
    let originalJSON: Data?

    private enum Key: String, CodingKey { case rxcodeLZFSE1 }

    private struct Archive: Encodable {
        let summary: ChatSession.Summary
        let payload: Data

        func encode(to encoder: Encoder) throws {
            try summary.encode(to: encoder)
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(payload, forKey: .rxcodeLZFSE1)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if container.contains(.rxcodeLZFSE1) {
            let payload = try container.decode(Data.self, forKey: .rxcodeLZFSE1)
            let json = try (payload as NSData).decompressed(using: .lzfse) as Data
            originalJSON = json
            session = try Self.decoder().decode(ChatSession.self, from: json)
        } else {
            originalJSON = nil
            session = try ChatSession(from: decoder)
        }
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encode(_ session: ChatSession) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .withoutEscapingSlashes
        let json = try encoder.encode(session)
        // Compression is optional. Never fail a transcript save for lack of a smaller representation.
        guard json.count >= 16_384 else { return json }
        return (try? compressed(json, summary: session.summary)) ?? json
    }

    static func compressed(_ json: Data, summary: ChatSession.Summary) throws -> Data? {
        let payload = try (json as NSData).compressed(using: .lzfse) as Data
        guard payload.count * 4 / 3 < json.count else { return nil }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(Archive(summary: summary, payload: payload))
        return data.count < json.count ? data : nil
    }
}
