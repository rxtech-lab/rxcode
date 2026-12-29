import Foundation

/// One checked installation. The host atomically saves the manifest and its
/// bytes with the resource, then materializes a private copy for each job.
public struct RuntimeSkillBundle: Codable, Sendable, Equatable {
    public struct File: Codable, Sendable, Equatable {
        public let path: String
        public let data: Data
        public let executable: Bool
        public let digest: String

        public init(path: String, data: Data, executable: Bool) {
            self.path = path
            self.data = data
            self.executable = executable
            self.digest = data.runtimeDigest
        }
    }

    public let version: Int
    public let files: [File]
    public init(files: [File]) {
        self.version = 1
        self.files = files.sorted { $0.path < $1.path }
    }

    public func validate(instructions: String) throws {
        guard version == 1, (1...64).contains(files.count),
              files.first(where: { $0.path == "SKILL.md" })?.data == Data(instructions.utf8),
              instructions.utf8.count <= 64_000, !instructions.isEmpty else {
            throw RuntimeFailure("Choose a complete skill with matching SKILL.md and at most 64 files.")
        }
        let allowed = Set(["md", "txt", "sh", "py", "js", "json", "yaml", "yml", "toml", "html",
                           "css", "csv", "xml", "svg", "tmpl", "jinja", "jinja2", "mustache"])
        var names = Set<String>()
        var folders = Set<String>()
        var size = 0
        for file in files {
            size += file.data.count
            let path = file.path.lowercased()
            let parts = path.components(separatedBy: "/")
            guard size <= 512 * 1024, path.utf8.count <= 256, parts.count <= 8,
                  file.path.range(of: #"\A[a-zA-Z0-9_-][a-zA-Z0-9._-]*(/[a-zA-Z0-9_-][a-zA-Z0-9._-]*)*\z"#,
                                  options: .regularExpression) != nil,
                  names.insert(path).inserted, !folders.contains(path),
                  let ext = parts.last?.components(separatedBy: ".").last, allowed.contains(ext),
                  !file.executable || ["sh", "py", "js"].contains(ext),
                  file.digest == file.data.runtimeDigest, !file.data.contains(0),
                  let source = String(data: file.data, encoding: .utf8) else {
                throw RuntimeFailure("Invalid or unsupported skill file. Use up to 512 KiB of portable text files.")
            }
            for depth in 1..<parts.count {
                let directory = parts.prefix(depth).joined(separator: "/")
                guard !names.contains(directory) else { throw RuntimeFailure("Conflicting skill paths.") }
                folders.insert(directory)
            }
            guard (file.path + "\n" + source).range(
                of: #"(?i)(bearer|token|credential|pass(word|phrase)|api[-_ ]?key|private[-_ ]?key|secret|authorization|cookie|sk-|gh[pousr]_|xox[baprs]-|[a-z0-9_+=-]{32,}|://|/Users/|/Volumes/|localhost|127\.0\.0\.1|rxcode[-_]ide|ide__)"#,
                options: .regularExpression) == nil else {
                throw RuntimeFailure("Remove credentials, service URLs and Mac-specific dependencies before sharing.")
            }
        }
    }
}
