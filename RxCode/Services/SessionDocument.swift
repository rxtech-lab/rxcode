import Foundation
import RxCodeCore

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
