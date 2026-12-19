import Darwin
import Foundation

/// SwiftData may migrate a store even when another build still has it open.
/// Keep one lock per data directory, shared by all windows in this process.
nonisolated final class WorkspaceStorageLock {
    private let descriptor: Int32

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(".rxcode.lock")
        let fd = open(url.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        descriptor = fd
    }

    deinit {
        // Leave the file in place so contenders always lock the same inode.
        close(descriptor)
    }
}
