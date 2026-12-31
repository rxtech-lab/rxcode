import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Transient credentials travel inside the pairing envelope. Only the derived
/// submission (caption and local file paths) enters history or a provider prompt.
public struct RuntimeFileShare: Codable, Sendable {
    public struct File: Codable, Sendable {
        public let ticket: String
        public let key: Data
        public let filename: String
        public let size: Int

        public init(ticket: String, key: Data, filename: String, size: Int) {
            self.ticket = ticket
            self.key = key
            self.filename = filename
            self.size = size
        }

        package func open(_ ciphertext: Data) throws -> Data {
            guard ciphertext.count == size + 28 else { throw RuntimeFailure("Incomplete shared file.") }
            return try AES.GCM.open(.init(combined: ciphertext), using: SymmetricKey(data: key))
        }
    }

    public let id: UUID
    public let agent: UUID
    public let provider: RuntimeProvider
    public let model: String?
    public var agentTools: Bool?
    public let caption: String
    public let files: [File]

    public init(id: UUID, agent: RuntimeAgent, caption: String, files: [File]) {
        self.id = id
        self.agent = agent.id
        self.provider = agent.provider
        self.model = agent.model
        self.caption = caption
        self.files = files
    }

    package var directory: String { "Shared-" + id.uuidString }

    package func name(at index: Int) -> String {
        let safe = files[index].filename.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) ? String($0) : "_"
        }.joined()
        return "\(index + 1)-\(safe)"
    }

    public func submission() throws -> RuntimeSubmission {
        guard (1...10).contains(files.count), caption.utf16.count <= 32_000,
              files.allSatisfy({ file in
                  (1...Int(RuntimeFileMetadata.attachmentLimit)).contains(file.size) && file.key.count == 32
                      && (1...8192).contains(file.ticket.utf8.count) && file.ticket.utf8.allSatisfy { (33...126).contains($0) }
                      && (1...250).contains(file.filename.utf8.count)
                      && !file.filename.contains("/") && !file.filename.contains("\0")
              }) else { throw RuntimeFailure("Invalid shared files.") }
        let paths = files.indices.map { directory + "/" + name(at: $0) }.joined(separator: "\n")
        let prompt = [caption, "Shared files in the working directory:\n" + paths].filter { !$0.isEmpty }.joined(separator: "\n\n")
        var message = RuntimeSubmission(id: id, agent: agent, provider: provider, model: model, prompt: prompt)
        message.agentTools = agentTools
        return message
    }
}
