import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

enum Workspace {
    static func executable(_ name: String) -> URL? {
        let paths = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        return paths.split(separator: ":").filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: String($0)).appendingPathComponent(name)
        }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func git(_ root: URL, _ arguments: [String]) throws -> String {
        guard let git = executable("git") else { throw RuntimeFailure("Git is unavailable") }
        let process = Process()
        process.executableURL = git
        process.currentDirectoryURL = root
        process.arguments = ["--no-pager", "-c", "core.fsmonitor=false"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { _, v in v }
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { try? output.fileHandleForReading.close() }
        var data = Data()
        while let part = try output.fileHandleForReading.read(upToCount: 65536), !part.isEmpty {
            if data.count < 1_000_000 { data.append(part) }
        }
        guard Runtime.wait(for: process) else {
            throw RuntimeFailure("Git operation failed. Check repository access on the runtime.")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    /// Runs read-only commands that compare files, without the project's own Git configuration.
    ///
    /// Agents can edit that configuration, and Git runs the filters and hooks it names. These
    /// commands run outside the agent's container, so they use a temporary Git directory that
    /// borrows only the project's objects and index.
    static func inspect(_ root: URL, _ commands: [[String]]) throws -> [String] {
        let files = FileManager.default
        let paths = try git(
            root, ["rev-parse", "--git-path", "objects", "--git-path", "index", "--git-path", "info/exclude"]
        ).components(separatedBy: "\n").map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : root.appendingPathComponent($0) }
        guard paths.count == 3 else { throw RuntimeFailure("Invalid Git repository") }
        let revision = try? git(root, ["rev-parse", "--verify", "--quiet", "HEAD"])
        let folder = files.temporaryDirectory.appendingPathComponent("rxcode-git-" + UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        for name in ["objects/info", "refs", "info"] {
            try files.createDirectory(
                at: folder.appendingPathComponent(name), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let format = revision?.count == 64 ? "1\n[extensions]\n\tobjectFormat = sha256\n" : "0\n"
        for (name, text) in [
            ("config", "[core]\n\tbare = false\n\trepositoryFormatVersion = " + format),
            ("HEAD", (revision ?? "ref: refs/heads/main") + "\n"),
            ("objects/info/alternates", paths[0].path + "\n"),
        ] { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
        for (source, name) in [(paths[1], "index"), (paths[2], "info/exclude")]
        {
            guard let attributes = try? files.attributesOfItem(atPath: source.path),
                attributes[.type] as? FileAttributeType == .typeRegular
            else { continue }
            let copy = folder.appendingPathComponent(name)
            try Data(contentsOf: source).write(to: copy)
            // Git compares files with the age of the index to find edits made right after it.
            if let date = attributes[.modificationDate] {
                try files.setAttributes([.modificationDate: date], ofItemAtPath: copy.path)
            }
        }
        return try commands.map {
            try git(
                root, ["--git-dir=" + folder.path, "--work-tree=" + root.path] + $0
                    // Checking inside a submodule would use the submodule's configuration.
                    + ["--ignore-submodules=dirty"])
        }
    }

    static func info(id: UUID, root: URL, flowcyProjectID: String? = nil) -> RuntimeWorkspace {
        let origin = try? git(root, ["config", "--local", "--get", "remote.origin.url"])
        var info = RuntimeWorkspace(
            id: id, path: root.path, branch: try? git(root, ["branch", "--show-current"]),
            revision: try? git(root, ["rev-parse", "HEAD"]),
            dirty: (try? inspect(root, [["status", "--porcelain"]]).first?.isEmpty) == false,
            repositoryID: origin.flatMap(RuntimeWorkspace.repositoryID(for:)), flowcyProjectID: flowcyProjectID)
        info.githubRepository = origin.flatMap(RuntimeGitHub.repository)
        return info
    }

    static func folder(_ name: String, under base: URL, create: Bool) throws -> URL {
        guard !name.isEmpty, name.count < 128, name.first != ".",
            name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) })
        else {
            throw RuntimeFailure("Choose a single folder name under the runtime workspaces directory")
        }
        let url = base.appendingPathComponent(name, isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw RuntimeFailure("Invalid workspace")
        }
        return url
    }

    /// Creates the folder for a clone. An empty one is reused, because earlier
    /// versions left it behind when cloning failed.
    static func emptyFolder(_ name: String, under base: URL) throws -> URL {
        let path = base.appendingPathComponent(name).path
        guard FileManager.default.fileExists(atPath: path) else {
            return try folder(name, under: base, create: true)
        }
        let existing = try folder(name, under: base, create: false)
        guard try FileManager.default.contentsOfDirectory(atPath: existing.path).isEmpty else {
            throw RuntimeFailure("A folder named \(name) already exists on the runtime. Link it or choose another name.")
        }
        return existing
    }

    // Checking a large file's digest must not block the runtime actor.
    @concurrent static func transfer(_ root: URL, path: String, command: RuntimeCommand) async throws -> RuntimeReply {
        try files(root, path: path, command: command)
    }

    private static func revision(_ info: stat) -> String {
        #if canImport(Glibc)
            let change = info.st_ctim
            let modified = info.st_mtim
        #else
            let change = info.st_ctimespec
            let modified = info.st_mtimespec
        #endif
        let token = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(change.tv_sec):\(change.tv_nsec):\(modified.tv_sec):\(modified.tv_nsec)"
        return Data(token.utf8).runtimeDigest
    }

    private static func transfer(_ file: FileHandle, info: stat, command: RuntimeCommand) throws -> RuntimeReply {
        let size = Int64(info.st_size)
        let token = revision(info)
        let stale = RuntimeFailure("File changed. Reload before downloading.")
        var reply = RuntimeReply()
        switch command {
        case .agentBrowserFrame(_, _, let after):
            guard (4...RuntimeFileMetadata.maximumChunk).contains(Int(size)) else {
                throw RuntimeFailure("Invalid browser frame size.")
            }
            reply.revision = token
            if after != token {
                guard let image = try file.read(upToCount: Int(size)), image.count == size,
                      image.starts(with: [0xff, 0xd8, 0xff]), image.suffix(2).elementsEqual([0xff, 0xd9])
                else { throw RuntimeFailure("Expected a JPEG browser frame.") }
                reply.data = image
            }
        case .fileMetadata:
            let checksum = try RuntimeFileMetadata.digest(of: file, size: size)
            reply.fileMetadata = .init(size: size, revision: token, sha256: checksum)
        case .readRange(_, _, let expected, let offset, let count):
            guard expected == token else { throw stale }
            guard (1...RuntimeFileMetadata.maximumChunk).contains(count), offset >= 0,
                  offset < size, Int64(count) <= size - offset else {
                throw RuntimeFailure("Invalid file range.")
            }
            try file.seek(toOffset: UInt64(offset))
            guard let bytes = try file.read(upToCount: count), bytes.count == count else { throw stale }
            reply.revision = token
            reply.data = bytes
        default: throw RuntimeFailure("Invalid file operation.")
        }
        var final = stat()
        guard fstat(file.fileDescriptor, &final) == 0, final.st_nlink == 1, revision(final) == token else {
            throw stale
        }
        return reply
    }

    static func removeBrowserFrame(for run: RuntimeRun, under root: URL) {
        guard run.isPersonalAgentMessage, let agent = run.submission.agent,
              let fd = try? directory(root, components: ["agents", agent.uuidString]) else { return }
        defer { close(fd) }
        unlinkat(fd, run.browserFrameName, 0)
    }

    // Traverse from an opened directory, refusing symlinks at every level.
    // A concurrent rename cannot redirect the final open or replace to a symlink target.
    private static func directory(_ root: URL, components: ArraySlice<String>) throws -> Int32 {
        let invalid = RuntimeFailure("Invalid or inaccessible workspace path")
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(root.path, flags)
        guard fd >= 0 else { throw invalid }
        for name in components {
            let next = openat(fd, name, flags)
            close(fd)
            guard next >= 0 else { throw invalid }
            fd = next
        }
        return fd
    }

    static func files(_ root: URL, path: String, command: RuntimeCommand) throws -> RuntimeReply {
        let invalid = RuntimeFailure("Invalid or inaccessible workspace path")
        let components = path.isEmpty ? [] : path.components(separatedBy: "/")
        guard components.allSatisfy({ !["", ".", "..", ".git"].contains($0) && !$0.contains("\0") })
        else { throw invalid }
        let listing: Bool
        if case .list = command { listing = true } else { listing = false }
        let fd = try directory(root, components: components.dropLast(listing ? 0 : 1))
        defer { close(fd) }
        var reply = RuntimeReply()
        if listing {
            guard let dir = fdopendir(dup(fd)) else { throw invalid }
            defer { closedir(dir) }
            var names = [String]()
            while let entry = readdir(dir) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                guard ![".", "..", ".git"].contains(name) else { continue }
                var statbuf = stat()
                guard fstatat(fd, name, &statbuf, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                switch statbuf.st_mode & S_IFMT {
                case S_IFDIR: names.append(name + "/")
                case S_IFREG: names.append(name)
                default: continue
                }
                guard names.count < 8192 else { throw RuntimeFailure("Directory too large") }
            }
            reply.files = names.sorted()
            return reply
        }
        guard let name = components.last else { throw invalid }
        let source = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        var mode: mode_t = 0o600
        if source >= 0 {
            let file = FileHandle(fileDescriptor: source, closeOnDealloc: true)
            defer { try? file.close() }
            var meta = stat()
            guard fstat(source, &meta) == 0, meta.st_mode & S_IFMT == S_IFREG, meta.st_nlink == 1,
                  meta.st_size >= 0 else { throw invalid }
            switch command {
            case .fileMetadata, .readRange, .agentBrowserFrame: return try transfer(file, info: meta, command: command)
            default: break
            }
            guard meta.st_size <= RuntimeFileMetadata.editorLimit else { throw invalid }
            mode = meta.st_mode & 0o777
            let bytes = try file.read(upToCount: RuntimeFileMetadata.editorLimit + 1) ?? Data()
            guard bytes.count <= RuntimeFileMetadata.editorLimit else { throw invalid }
            reply.revision = bytes.runtimeDigest
            reply.data = bytes
        } else if errno != ENOENT {
            throw invalid
        }
        switch command {
        case .rename(_, _, let destination, let revision):
            guard !["", ".", "..", ".git"].contains(destination),
                !destination.contains("/"), !destination.contains("\0"),
                revision == reply.revision
            else { throw RuntimeFailure("Invalid name or stale file revision.") }
            // Creating the destination link fails atomically if a file already exists.
            guard linkat(fd, name, fd, destination, 0) == 0 else {
                throw RuntimeFailure("Cannot rename file. Check the destination name.")
            }
            guard unlinkat(fd, name, 0) == 0 else {
                throw RuntimeFailure("Both names remain. Check the workspace before retrying.")
            }
            return RuntimeReply()
        case .delete(_, _, let revision):
            guard revision == reply.revision else { throw RuntimeFailure("File changed. Reload before deleting.") }
            guard unlinkat(fd, name, 0) == 0 else { throw invalid }
            return RuntimeReply()
        case .taskBoard, .agentBrowserFrame, .agentApps:
            return reply
        case .save(_, _, let bytes, let revision), .saveTaskBoard(_, let bytes, let revision):
            if case .saveTaskBoard = command {
                guard revision == reply.revision else {
                    throw RuntimeFailure("Task board changed. Reload before saving.")
                }
                guard bytes.count <= 2_000_000 else { throw RuntimeFailure("Task boards can be up to 2 MB.") }
                guard (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any] else {
                    throw RuntimeFailure("Invalid task board. Expected a JSON object.")
                }
            } else if bytes.count > 2_000_000 || revision != reply.revision {
                throw RuntimeFailure("File changed or too large. Reload before saving.")
            }
            let temporary = ".rxcode-" + UUID().uuidString
            let dest = openat(fd, temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode)
            guard dest >= 0 else { throw invalid }
            defer { unlinkat(fd, temporary, 0) }
            let handle = FileHandle(fileDescriptor: dest, closeOnDealloc: true)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try handle.close()
            if revision == nil {
                guard linkat(fd, temporary, fd, name, 0) == 0 else { throw invalid }
            } else {
                guard renameat(fd, temporary, fd, name) == 0 else { throw invalid }
            }
            reply.data = nil
            reply.revision = bytes.runtimeDigest
        default:
            if source < 0 { throw invalid }
        }
        return reply
    }
}

extension Workspace {
    /// Snapshot through the same descriptor-relative, no-symlink reads as project downloads.
    @concurrent static func snapshotAttachment(_ root: URL, path: String, destination: URL,
                                               image: Bool) async throws -> RuntimeAgentDelivery.File {
        let id = UUID()
        let path = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard !image || ["jpg","jpeg","png","gif","webp","heic","heif","tiff","bmp"].contains((name as NSString).pathExtension.lowercased()),
              let meta = try files(root, path: path, command: .fileMetadata(id, path: path)).fileMetadata,
              (1...Int64(RuntimeFileMetadata.attachmentLimit)).contains(meta.size) else {
            throw RuntimeFailure("Invalid attachment or file exceeds 25 MiB")
        }
        var data = Data()
        while data.count < meta.size {
            try Task.checkCancellation()
            let count = min(RuntimeFileMetadata.maximumChunk, Int(meta.size) - data.count)
            guard let part = try files(root, path: path, command: .readRange(id, path: path,
                revision: meta.revision, offset: Int64(data.count), count: count)).data else {
                throw RuntimeFailure("Attachment unavailable")
            }
            data.append(part)
        }
        guard data.runtimeDigest == meta.sha256 else { throw RuntimeFailure("File changed") }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: destination.appendingPathComponent(id.uuidString), options: .atomic)
        return .init(id: id, name: name, size: data.count, digest: meta.sha256)
    }
}
