import CryptoKit
import Foundation

/// Shared on-disk convention for Film Studio, Lyric Studio and RxCode.
/// Each app owns its index and can remove its files independently. APFS clones
/// share blocks until modified, including when one app repairs a bad download.
nonisolated enum SharedModelStorage {
    static let root = URL.applicationSupportDirectory.appending(path: "RxLab/Models", directoryHint: .isDirectory)

    /// A same-volume rename preserves relative links, timestamps, partial
    /// transfers and markers. Older builds still reach the files via the alias.
    static func directory(_ name: String, legacy: URL, under base: URL = root) -> URL {
        let fm = FileManager.default
        let target = base.appending(path: name, directoryHint: .isDirectory)
        if (try? fm.destinationOfSymbolicLink(atPath: legacy.path)) != nil {
            return legacy.resolvingSymlinksInPath().standardizedFileURL.path == target.standardizedFileURL.path ? target : legacy
        }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: legacy.path) {
                // Never replace an existing library or silently hide a conflicting one.
                guard !fm.fileExists(atPath: target.path) else { return legacy }
                try fm.moveItem(at: legacy, to: target)
            } else {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try fm.createSymbolicLink(at: legacy, withDestinationURL: target)
        } catch {
            if fm.fileExists(atPath: legacy.path) { return legacy }
        }
        return target
    }

    /// Look up immutable weights by size, then check the published digest on
    /// a private snapshot. Never write into the source or a resumable partial.
    static func reuse(sha256: String?, size: Int64?, at destination: URL, under base: URL = root,
                      progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> Bool {
        guard let sha256, sha256.count == 64, let size, size > 0,
              destination.standardizedFileURL.path.hasPrefix(base.standardizedFileURL.path + "/") else { return false }
        let job = Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard !fm.fileExists(atPath: destination.path),
                  let files = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey],
                                            options: [.skipsHiddenFiles]) else { return false }
            let temp = destination.deletingLastPathComponent().appending(path: ".clone-" + UUID().uuidString)
            while let source = files.nextObject() as? URL {
                try Task.checkCancellation()
                guard !["part", "partial", "ok"].contains(source.pathExtension),
                      let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == Int(size) else { continue }
                try fm.createDirectory(at: temp.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard clonefile(source.path, temp.path, UInt32(CLONE_NOFOLLOW)) == 0 else { continue }
                defer { try? fm.removeItem(at: temp) }
                guard let input = try? FileHandle(forReadingFrom: temp) else { continue }
                defer { try? input.close() }
                var hash = SHA256()
                var count: Int64 = 0
                while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {
                    try Task.checkCancellation()
                    hash.update(data: chunk)
                    count += Int64(chunk.count)
                    progress(count)
                }
                if hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 {
                    try Task.checkCancellation()
                    try fm.moveItem(at: temp, to: destination)
                    return true
                }
            }
            return false
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }
}
