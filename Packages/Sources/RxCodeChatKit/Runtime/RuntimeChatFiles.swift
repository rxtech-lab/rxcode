import Foundation
import RuntimeProtocol

/// Pull immutable files through the authenticated chat connection. No provider
/// paths, user account credentials or public URLs cross the pairing boundary.
enum RuntimeChatFiles {
    static func fetchKey(_ history: [RuntimeRun], online: Bool) -> [UUID] {
        online ? history.flatMap { $0.events.flatMap { $0.delivery?.files.map(\.id) ?? [] } } : []
    }

    @MainActor static func download(_ file: RuntimeAgentDelivery.File, run: UUID, machine: String,
                                    request: RuntimeHistory.Request) async throws -> URL {
        guard (1...RuntimeFileMetadata.attachmentLimit).contains(file.size), !file.name.isEmpty,
              ![".", ".."].contains(file.name), !file.name.contains("/"), !file.name.contains("\0")
        else { throw RuntimeFailure("Invalid attachment") }
        let folder = URL.cachesDirectory.appending(path: "RuntimeAgentHistory")
            .appending(component: Data(machine.utf8).runtimeDigest).appending(component: run.uuidString)
            .appending(component: file.id.uuidString)
        let url = folder.appending(component: file.name)
        if await cached(url, file) { return url }
        var data = Data()
        while data.count < file.size {
            try Task.checkCancellation()
            let count = min(RuntimeFileMetadata.maximumChunk, file.size - data.count)
            let reply = try await request(.agentAttachment(run: run, file: file.id, offset: Int64(data.count), count: count))
            guard let bytes = reply.data, bytes.count == count else { throw RuntimeFailure("Incomplete attachment") }
            data.append(bytes)
        }
        try await save(data, digest: file.digest, to: url)
        return url
    }

    @concurrent private static func cached(_ url: URL, _ file: RuntimeAgentDelivery.File) async -> Bool {
        guard let data = try? Data(contentsOf: url), data.count == file.size else { return false }
        return data.runtimeDigest == file.digest
    }

    @concurrent private static func save(_ data: Data, digest: String, to url: URL) async throws {
        guard data.runtimeDigest == digest else { throw RuntimeFailure("Attachment verification failed") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
