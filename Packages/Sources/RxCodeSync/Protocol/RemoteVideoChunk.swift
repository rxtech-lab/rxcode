import Foundation
import RxCodeCore

/// Bounded binary ranges for paired previews. Leave room for both base64 layers
/// within the direct and relay frame limits.
public struct RemoteVideoChunk: Codable, Sendable {
    static let limit = 1024 * 1024
    public let offset: Int64
    public let total: Int64
    public let modified: Date
    public let bytes: Data

    public static func read(path: String, offset: Int64, projects: [String]) throws -> Self {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard FilePreviewFormat.isVideo(url.lastPathComponent),
              projects.contains(where: {
                  let root = URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
                  return url.path.hasPrefix(root + "/")
              }) else { throw CocoaError(.fileReadNoPermission) }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard info.isRegularFile == true, let size = info.fileSize, let modified = info.contentModificationDate,
              offset >= 0, offset < size else { throw CocoaError(.fileReadCorruptFile) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(offset))
        let count = min(limit, size - Int(offset))
        guard let bytes = try file.read(upToCount: count), bytes.count == count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Self(offset: offset, total: Int64(size), modified: modified, bytes: bytes)
    }
}

/// The preview owns its temporary file until dismissal. Never expose partial data to AVKit.
public actor RemoteVideoDownload {
    private let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
    private var output: FileHandle?
    private var modified: Date?
    private var total: Int64?
    private var received: Int64 = 0

    public init() {}

    deinit {
        try? output?.close()
        try? FileManager.default.removeItem(at: folder)
    }

    public func append(_ chunk: RemoteVideoChunk, name: String) throws -> URL? {
        try Task.checkCancellation()
        guard FilePreviewFormat.isVideo(name), (name as NSString).lastPathComponent == name,
              chunk.offset == received, chunk.total > received,
              chunk.bytes.count == min(Int64(RemoteVideoChunk.limit), chunk.total - received),
              total == nil || total == chunk.total, modified == nil || modified == chunk.modified else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let url = folder.appending(component: name)
        if output == nil {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data().write(to: url, options: .withoutOverwriting)
            output = try FileHandle(forWritingTo: url)
            modified = chunk.modified
            total = chunk.total
        }
        try output?.write(contentsOf: chunk.bytes)
        received += Int64(chunk.bytes.count)
        guard received == chunk.total else { return nil }
        try output?.close()
        output = nil
        return url
    }
}
