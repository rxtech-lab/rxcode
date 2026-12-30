import Foundation
import RuntimeProtocol

extension Runtime {
    /// Keep HTTPS in the packaged Go adapter so the standalone Swift worker
    /// can start without libcurl. Only the ticket crosses stdin, never the key.
    @concurrent private static func download(_ file: RuntimeFileShare.File, using adapter: URL) async throws -> Data {
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = adapter
        process.arguments = ["download-attachment", String(file.size + 28)]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        try input.fileHandleForWriting.write(contentsOf: Data(file.ticket.utf8))
        try input.fileHandleForWriting.close()
        let bytes = try output.fileHandleForReading.readToEnd()
        guard wait(for: process), let bytes, bytes.count == file.size + 28 else {
            throw RuntimeFailure("Incomplete shared file.")
        }
        return bytes
    }

    func receiveFiles(_ share: RuntimeFileShare, device: String?) async throws -> RuntimeRun {
        guard let serviceAdapter else { throw RuntimeFailure("Shared file downloads are unavailable.") }
        return try await receiveFiles(share, device: device) { try await Self.download($0, using: serviceAdapter) }
    }

    func receiveFiles(_ share: RuntimeFileShare, device: String?,
                      download: @Sendable (RuntimeFileShare.File) async throws -> Data) async throws -> RuntimeRun {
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
