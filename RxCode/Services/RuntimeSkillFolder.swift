import Darwin
import Foundation
import RuntimeProtocol

/// Read a user-selected folder once. The confirmation transfers these exact
/// bytes, even if something changes on disk while the user reviews the files.
nonisolated enum RuntimeSkillFolder {
    static let invalid = RuntimeFailure("Choose a complete matching skill folder without hidden files, links, credentials or local dependencies.")

    static func read(_ folder: URL, instructions: String) throws -> RuntimeSkillBundle {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        guard folder.isFileURL else { throw invalid }
        let root = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw invalid }
        defer { close(root) }
        var files: [RuntimeSkillBundle.File] = []
        var remaining = 512 * 1024
        var entries = 0

        func visit(_ directory: Int32, prefix: String, depth: Int) throws {
            guard depth < 12 else { throw invalid }
            let copy = dup(directory)
            guard copy >= 0 else { throw invalid }
            guard let listing = fdopendir(copy) else { close(copy); throw invalid }
            defer { closedir(listing) }
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(listing) else {
                    guard errno == 0 else { throw invalid }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name else { throw invalid }
                if name == "." || name == ".." { continue }
                entries += 1
                guard entries <= 128, !name.hasPrefix("."), !name.contains("/") else { throw invalid }
                var metadata = stat()
                guard fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { throw invalid }
                let kind = metadata.st_mode & S_IFMT
                guard kind == S_IFREG || kind == S_IFDIR else { throw invalid }
                let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw invalid }
                defer { close(fd) }
                var opened = stat()
                guard fstat(fd, &opened) == 0, opened.st_ino == metadata.st_ino, opened.st_dev == metadata.st_dev,
                      opened.st_flags & UInt32(UF_HIDDEN) == 0, opened.st_mode & S_IFMT == kind else { throw invalid }
                let path = prefix + name
                if kind == S_IFDIR {
                    try visit(fd, prefix: path + "/", depth: depth + 1)
                } else {
                    guard files.count < 64, opened.st_nlink == 1, opened.st_size <= remaining else { throw invalid }
                    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    let data = try file.read(upToCount: remaining + 1) ?? Data()
                    guard data.count == opened.st_size, let text = String(data: data, encoding: .utf8),
                          !RuntimeShareSource.unsafeText(text), !RuntimeShareSource.unsafeText(path) else { throw invalid }
                    remaining -= data.count
                    files.append(.init(path: path, data: data, executable: opened.st_mode & S_IXUSR != 0))
                }
            }
        }

        try visit(root, prefix: "", depth: 0)
        guard files.first(where: { $0.path == "SKILL.md" })?.data == Data(instructions.utf8) else { throw invalid }
        let bundle = RuntimeSkillBundle(files: files)
        try bundle.validate(instructions: instructions)
        // The cached marketplace record contains no inventory. Fail closed for
        // explicit relative references that the selected folder cannot satisfy.
        let paths = Set(files.map(\.path))
        let references = try NSRegularExpression(
            pattern: #"(?i)(?<![\w.-])(?:\./)?((?:[a-z0-9_-][\w.-]*/)*[a-z0-9_-][\w.-]*\.(?:py|js|sh|md|txt|json|ya?ml|toml|html|css|csv|xml|svg|tmpl|jinja2?|mustache))\b"#)
        for match in references.matches(in: instructions, range: NSRange(instructions.startIndex..., in: instructions)) {
            guard let range = Range(match.range(at: 1), in: instructions),
                  paths.contains(String(instructions[range])) else { throw invalid }
        }
        return bundle
    }
}
