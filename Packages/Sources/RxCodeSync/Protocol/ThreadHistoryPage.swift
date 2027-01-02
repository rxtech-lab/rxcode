import CryptoKit
import Foundation
import RxCodeCore

/// Cache hints are scoped to a single subscription and sent inside its encrypted envelope.
/// A miss, including a serialization difference between versions, sends the full message.
public enum ThreadHistoryPage {
    public static let limit = 30

    @concurrent public static func fingerprints(_ messages: [ChatMessage]) async -> [String: String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var result = [String: String]()
        for message in messages.suffix(limit) {
            guard !Task.isCancelled else { return [:] }
            guard !message.isStreaming, let bytes = try? encoder.encode(message) else { continue }
            result[message.id.uuidString] = Data(SHA256.hash(data: bytes)).base64EncodedString()
        }
        return result
    }

    @concurrent public static func transfer(_ page: [ChatMessage], cached: [String: String]?) async
        -> (messages: [ChatMessage], order: [UUID]?) {
        guard let cached, !cached.isEmpty, cached.count <= limit else { return (page, nil) }
        let current = await fingerprints(page)
        let changed = page.filter { message in
            let key = message.id.uuidString
            guard let fingerprint = current[key] else { return true }
            return cached[key] != fingerprint
        }
        return (changed, changed.count == page.count ? nil : page.map(\.id))
    }

    public static func restore(_ messages: [ChatMessage], order: [UUID], cached: [ChatMessage]) -> [ChatMessage]? {
        guard order.count <= limit, Set(order).count == order.count else { return nil }
        let needed = Set(order)
        var byID = [UUID: ChatMessage]()
        for message in cached.reversed() where needed.contains(message.id) {
            byID[message.id] = message
            if byID.count == order.count { break }
        }
        for message in messages { byID[message.id] = message }
        let page = order.compactMap { byID[$0] }
        return page.count == order.count ? page : nil
    }
}
