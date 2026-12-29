import Foundation
import RuntimeProtocol
import RxCodeCore

/// A Linux path is only meaningful on the paired host and within a linked project.
/// No conversion to a local file URL is needed to resolve a link.
nonisolated struct RuntimeFileReference: Identifiable, Sendable {
    let id = UUID()
    let machineID: String
    let workspace: RuntimeWorkspace
    let path: String
    let line: Int?
    var name: String { String(path.split(separator: "/").last ?? "") }
    var directory: String { String(path.dropLast(name.count)) }

    init?(machineID: String, workspace: RuntimeWorkspace, link: LocalFileLink) {
        var path = link.path
        if path.hasPrefix("/") {
            let root = workspace.path + "/"
            guard path.hasPrefix(root) else { return nil }
            path.removeFirst(root.count)
        }
        guard !machineID.isEmpty, path.components(separatedBy: "/").allSatisfy({
            !["", ".", "..", ".git"].contains($0) && !$0.contains("\0")
        }) else { return nil }
        self.machineID = machineID
        self.workspace = workspace
        self.path = path
        self.line = link.line.flatMap { $0 > 0 ? $0 : nil }
    }

    static func link(_ url: URL) -> LocalFileLink? {
        // URL parses a relative "main.swift:42" as an opaque scheme.
        if let short = url.absoluteString.wholeMatch(of: #/([\w.-]+\.[\w-]+):(\d+)(?::(\d+))?/#) {
            return .init(path: String(short.1), line: Int(short.2), column: short.3.flatMap { Int($0) })
        }
        guard url.scheme == "rxcode-workspace" || url.isFileURL || url.scheme == nil,
              url.host()?.isEmpty != false else { return nil }
        var path = url.path(percentEncoded: false)
        var line = url.fragment.flatMap { value in
            value.first == "L" ? Int(value.dropFirst().prefix(while: \.isNumber)) : nil
        }
        if let suffix = path.firstMatch(of: #/:(\d+)(?::\d+)?$/#) {
            line = Int(suffix.1)
            path.removeSubrange(suffix.range)
        }
        return .init(path: path, line: line)
    }
}

/// One private directory per open file and revision, retained only for the
/// lifetime of its preview. Explicit exports are independent copies.
actor RuntimeFileTransfer {
    typealias Request = @MainActor @Sendable (RuntimeCommand) async throws -> RuntimeReply
    let reference: RuntimeFileReference
    private let request: Request
    private let folder: URL
    private var metadata: RuntimeFileMetadata?
    private var offset: Int64 = 0
    private var invalidated = false

    init(_ reference: RuntimeFileReference, request: @escaping Request) {
        self.reference = reference
        self.request = request
        folder = FileManager.default.temporaryDirectory.appending(component: "RxRuntime-" + UUID().uuidString)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func clear() {
        invalidated = true
        try? FileManager.default.removeItem(at: folder)
    }

    private func checkAccess() throws {
        try Task.checkCancellation()
        if invalidated { throw CancellationError() }
    }

    private var destination: URL { folder.appending(component: reference.name) }

    func prepare(ranges: Bool) async throws -> RuntimeFileMetadata {
        try checkAccess()
        if let metadata { return metadata }
        let workspace = reference.workspace.id
        let path = reference.path
        let reply = try await request(ranges ? .fileMetadata(workspace, path: path) : .read(workspace, path: path))
        try checkAccess()
        let info: RuntimeFileMetadata
        if ranges {
            guard let value = reply.fileMetadata, value.size >= 0, !value.revision.isEmpty, value.sha256.count == 64 else {
                throw RuntimeFailure("Missing file details.")
            }
            info = value
        } else {
            guard let data = reply.data, data.count <= RuntimeFileMetadata.editorLimit,
                  let digest = reply.revision, data.runtimeDigest == digest else {
                throw RuntimeFailure("The file could not be verified.")
            }
            info = .init(size: Int64(data.count), revision: digest, sha256: digest)
        }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let bytes = ranges ? Data() : (reply.data ?? Data())
            try bytes.write(to: destination, options: .withoutOverwriting)
            offset = Int64(bytes.count)
            metadata = info
            return info
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// A cancelled request or lost connection preserves the last written offset.
    /// A different revision cannot be appended, even on a newly opened connection.
    func download(progress: @MainActor @Sendable (Int64) -> Void) async throws -> URL {
        try checkAccess()
        guard let metadata else { throw RuntimeFailure("Load the file details first.") }
        let file = try FileHandle(forUpdating: destination)
        defer { try? file.close() }
        try file.truncate(atOffset: UInt64(offset))
        try file.seek(toOffset: UInt64(offset))
        await progress(offset)
        while offset < metadata.size {
            try checkAccess()
            let count = min(Int(metadata.size - offset), RuntimeFileMetadata.maximumChunk)
            let reply = try await request(.readRange(
                reference.workspace.id, path: reference.path, revision: metadata.revision, offset: offset, count: count))
            try checkAccess()
            guard reply.revision == metadata.revision, let bytes = reply.data, bytes.count == count else {
                throw RuntimeFailure("The remote file changed or the download was incomplete.")
            }
            try file.write(contentsOf: bytes)
            offset += Int64(count)
            await progress(offset)
        }
        try checkAccess()
        try file.seek(toOffset: 0)
        guard try RuntimeFileMetadata.digest(of: file, size: metadata.size) == metadata.sha256 else {
            clear()
            throw RuntimeFailure("The file did not match the original. Reload before downloading again.")
        }
        return destination
    }

    struct Source: Sendable {
        let text: String
        let editable: Bool
    }

    func source() throws -> Source? {
        try checkAccess()
        guard let metadata, metadata.size <= RuntimeFileMetadata.editorLimit, offset == metadata.size,
              FilePreviewFormat(fileName: reference.name).canReadSource(fileName: reference.name) else { return nil }
        let bytes = try Data(contentsOf: destination)
        guard let text = FilePreviewFormat.decodeSource(bytes) else { return nil }
        return .init(text: text, editable: String(data: bytes, encoding: .utf8) != nil && !bytes.contains(0))
    }
}
