import AgentMemory
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Working history never leaves the runtime. Each registration, agent and chat
/// has a separate directory and authenticated encryption key.
actor WhatsAppHistory {
    static let shared = WhatsAppHistory()

    struct Store: Sendable {
        let folder: URL
        fileprivate let secret: String
        fileprivate let agent: UUID
        fileprivate let chat: UUID

        init(root: URL, agent: UUID, chat: UUID, secret: String) {
            self.secret = secret
            self.agent = agent
            self.chat = chat
            folder = root.appendingPathComponent(Data(secret.utf8).runtimeDigest).appendingPathComponent(agent.uuidString)
                .appendingPathComponent(chat.uuidString)
        }
    }

    // Linux swift-crypto's SymmetricKey must stay inside the actor.
    private func historyKey(for store: Store) -> SymmetricKey {
        let context = Data("flowcy/whatsapp/history/v1/\(store.agent)/\(store.chat)".utf8)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(store.secret.utf8)),
            salt: Data(store.agent.uuidString.utf8), info: context, outputByteCount: 32)
    }

    /// One record per event and direction, so a repeated claim doesn't enter context twice.
    func record(_ messages: [JSONValue], event: UUID, outgoing: Bool, in store: Store) throws -> [JSONValue] {
        let key = historyKey(for: store)
        let fm = FileManager.default
        try fm.createDirectory(at: store.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = event.uuidString + (outgoing ? ".sent" : ".received")
        let url = store.folder.appendingPathComponent(name)
        if !fm.fileExists(atPath: url.path) {
            let bytes = try ChaChaPoly.seal(JSONEncoder().encode(messages), using: key,
                authenticating: Data(name.utf8)).combined
            try bytes.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        guard !outgoing else { return [] }
        let files = try fm.contentsOfDirectory(at: store.folder, includingPropertiesForKeys: [.contentModificationDateKey])
        let prior = files.compactMap { file -> (URL, Date)? in
            guard !file.lastPathComponent.hasPrefix(event.uuidString),
                  ["sent", "received"].contains(file.pathExtension),
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return (file, date)
        }.sorted { $0.1 < $1.1 }.suffix(24)
        var context = [JSONValue]()
        for (file, _) in prior {
            let data = try Data(contentsOf: file)
            let raw = try ChaChaPoly.open(.init(combined: data), using: key,
                authenticating: Data(file.lastPathComponent.utf8))
            context += try JSONDecoder().decode([JSONValue].self, from: raw)
        }
        return Array(context.suffix(24))
    }
}
