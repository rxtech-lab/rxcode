import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RuntimeProtocol

extension Runtime {
    /// Resolve tickets at the trusted service. A paired device cannot supply
    /// an arbitrary URL for the host to fetch or a path outside the agent.
    private static func download(_ file: RuntimeFileShare.File) async throws -> Data {
        struct Download: Decodable { let url: URL }
        var request = URLRequest(url: URL(string: "https://www.flowcy.dev/api/v1/rxcode/agent-attachments")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(file.ticket, forHTTPHeaderField: "X-Transfer-Ticket")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let url = try? JSONDecoder().decode(Download.self, from: data).url,
              url.scheme == "https", url.host != nil else { throw RuntimeFailure("Shared file unavailable.") }
        let (local, storage) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: local) }
        guard (storage as? HTTPURLResponse)?.statusCode == 200,
              try local.resourceValues(forKeys: [.fileSizeKey]).fileSize == file.size + 28
        else { throw RuntimeFailure("Incomplete shared file.") }
        return try Data(contentsOf: local)
    }

    func receiveFiles(_ share: RuntimeFileShare, device: String?,
                      download: @Sendable (RuntimeFileShare.File) async throws -> Data = Runtime.download) async throws -> RuntimeRun {
        let submission = try share.submission()
        func check() throws {
            try Task.checkCancellation()
            try authorize(.shareAgentFiles(share), device: device)
            guard !paused else { throw RuntimeFailure("Maintenance in progress") }
        }
        try check()
        // A lost acknowledgement can produce a retry with fresh transfer tickets.
        if runs.values.contains(where: { $0.submission.id == share.id }) {
            return try submit(submission, device: device)
        }
        _ = try prepareJob(submission, automated: false)
        let fm = FileManager.default
        let stage = root.appendingPathComponent(".share-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        for (index, file) in share.files.enumerated() {
            let bytes: Data
            do {
                bytes = try await download(file)
            } catch {
                // Never include a presigned URL or a ticket in a relay error.
                throw RuntimeFailure("Could not download a shared file. Retry the share from RxCode.")
            }
            try check()
            let url = stage.appendingPathComponent(share.name(at: index))
            try await Task.detached {
                try file.open(bytes).write(to: url, options: .withoutOverwriting)
            }.value
            try check()
        }
        // No suspension between the final permission check, publication and submission.
        if runs.values.contains(where: { $0.submission.id == share.id }) {
            return try submit(submission, device: device)
        }
        let home = try prepareJob(submission, automated: false).directory
        let target = home.appendingPathComponent(share.directory, isDirectory: true)
        try fm.moveItem(at: stage, to: target)
        do {
            return try submit(submission, device: device)
        } catch {
            if !runs.values.contains(where: { $0.submission.id == share.id }) { try? fm.removeItem(at: target) }
            throw error
        }
    }
}
