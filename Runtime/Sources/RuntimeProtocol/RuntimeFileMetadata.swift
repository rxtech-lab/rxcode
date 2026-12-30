import Foundation
#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// A workspace file at a specific point in time. The revision is an opaque
/// range-read token. Editing still uses the content digest returned by read.
public struct RuntimeFileMetadata: Codable, Equatable, Sendable {
    public static let maximumChunk = 512 * 1024
    public static let editorLimit = 2_000_000
    /// Match the plaintext limit for a presigned agent attachment.
    public static let attachmentLimit = 25 * 1024 * 1024
    public let size: Int64
    public let revision: String
    public let sha256: String
    /// Only the paired runtime can offer a route, inside its authenticated reply.
    /// Older runtimes and hosts without a public address omit this field.
    public var downloadURL: String?

    public init(size: Int64, revision: String, sha256: String) {
        self.size = size
        self.revision = revision
        self.sha256 = sha256
    }

    /// Check the actual bytes on disk without keeping large files in memory.
    public static func digest(of file: FileHandle, size: Int64) throws -> String {
        var hash = SHA256()
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let count = min(Self.maximumChunk, Int(remaining))
            guard let bytes = try file.read(upToCount: count), !bytes.isEmpty else {
                throw RuntimeFailure("The file is incomplete.")
            }
            hash.update(data: bytes)
            remaining -= Int64(bytes.count)
        }
        guard remaining == 0, try file.read(upToCount: 1)?.isEmpty != false else {
            throw RuntimeFailure("The file size changed.")
        }
        return Data(hash.finalize()).runtimeHex
    }
}
