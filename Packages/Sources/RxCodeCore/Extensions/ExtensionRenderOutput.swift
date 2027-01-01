import Darwin
import Foundation

/// Private staging and descriptor-relative publication on the destination volume.
public final class ExtensionRenderOutput: Sendable {
    public static let sandboxProfile = """
    (version 1)
    (deny default)
    (import "system.sb")
    (allow file-read* (subpath (param "BIN")) (subpath (param "JOB")) (subpath "/System") (subpath "/usr") (subpath "/Library/Fonts") (literal "/dev/null") (literal "/dev/urandom"))
    (allow file-write* (subpath (param "JOB")) (literal "/dev/null"))
    (allow process-exec (subpath (param "BIN")) (literal "/usr/bin/env"))
    (allow process-fork sysctl-read mach-lookup)
    (allow signal (target self) (target children))
    (allow file-read-metadata)
    """

    public let directory: URL
    public let destination: URL
    public var video: URL { directory.appending(path: "video.mp4") }
    public var project: URL { directory.appending(path: "project") }
    private let parent: FileHandle
    private let stage: FileHandle
    private let files: ExtensionFileAccess
    private let folder: String
    private let name: String

    public init(root: URL, output: String) throws {
        let components = output.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let last = components.last, last.lowercased().hasSuffix(".mp4"),
              !components.contains(where: { $0.isEmpty || $0.hasPrefix(".") }),
              !output.utf8.contains(0), !ExtensionFileAccess.isSensitive(components) else {
            throw Failure("Use a relative MP4 path inside the checkout, without hidden folders or traversal.")
        }
        name = last
        files = try ExtensionFileAccess(projectRoot: root)
        folder = components.count == 1 ? "." : components.dropLast().joined(separator: "/")
        parent = try files.openPath(folder, directory: true, unrestricted: false)
        let base = URL(filePath: try ExtensionFileAccess.resolvedPath(parent.fileDescriptor), directoryHint: .isDirectory)
        destination = base.appending(component: last)
        directory = base.appending(component: ".rxcode-render-" + UUID().uuidString)
        let temp = directory.lastPathComponent
        try Self.checkDestination(parent.fileDescriptor, last)
        guard mkdirat(parent.fileDescriptor, temp, 0o700) == 0 else { throw Failure("Cannot create temporary output beside the destination.") }
        let fd = openat(parent.fileDescriptor, temp, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure("Cannot open the temporary render directory.") }
        stage = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func checkDestination(_ fd: Int32, _ name: String) throws {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw Failure("The output must be a regular MP4, not a link or directory.")
            }
        } else if errno != ENOENT { throw Failure("Cannot inspect the output location.") }
    }

    /// Give the renderer a bounded snapshot. Imports and media paths cannot extend this grant.
    public func prepare(entry: String) throws {
        let sources = ["ts","tsx","js","jsx","json","mjs","cjs","mts","cts"]
        guard ["ts","tsx","js","jsx"].contains((entry as NSString).pathExtension) else {
            throw Failure("Use a TS, TSX, JS or JSX entry that registers the composition.")
        }
        _ = try files.openPath(entry, directory: false, unrestricted: false)
        var remaining = 512 * 1024 * 1024
        var count = 0
        func copy(_ path: String, depth: Int) throws {
            guard depth < 32 else { throw Failure("The project tree is too deep.") }
            for file in try files.list(path) where !file.hasPrefix(".") && file != "node_modules" {
                try Task.checkCancellation()
                count += 1
                guard count <= 50000 else { throw Failure("Too many project files to stage.") }
                let relative = path == "." ? file : path + "/" + file
                if (try? files.openPath(relative, directory: true, unrestricted: false)) != nil {
                    try copy(relative, depth: depth + 1)
                } else if relative.hasPrefix("public/") || sources.contains((file as NSString).pathExtension) {
                    let data = try files.read(relative)
                    remaining -= data.count
                    guard remaining >= 0 else { throw Failure("The project snapshot exceeds 512 MiB.") }
                    let target = project.appending(path: relative)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: target, options: .withoutOverwriting)
                }
            }
        }
        try copy(".", depth: 0)
    }

    public func commit() throws {
        let current = try files.openPath(folder, directory: true, unrestricted: false)
        var old = stat(), new = stat(), source = stat()
        guard fstat(parent.fileDescriptor, &old) == 0, fstat(current.fileDescriptor, &new) == 0,
              old.st_dev == new.st_dev, old.st_ino == new.st_ino,
              try ExtensionFileAccess.resolvedPath(stage.fileDescriptor) == directory.path,
              fstatat(stage.fileDescriptor, "video.mp4", &source, AT_SYMLINK_NOFOLLOW) == 0,
              source.st_mode & S_IFMT == S_IFREG, source.st_nlink == 1, source.st_size > 0 else {
            throw Failure("The output directory changed or the render is incomplete.")
        }
        try Self.checkDestination(parent.fileDescriptor, name)
        guard renameat(stage.fileDescriptor, "video.mp4", parent.fileDescriptor, name) == 0 else {
            throw Failure("Cannot replace the MP4. Check destination permissions and free space.")
        }
    }

    public func clean() throws {
        guard try ExtensionFileAccess.resolvedPath(stage.fileDescriptor) == directory.path else {
            throw Failure("Temporary directory moved. Cleanup was stopped.")
        }
        try FileManager.default.removeItem(at: directory)
    }

    public struct Failure: LocalizedError, Sendable {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }
}
