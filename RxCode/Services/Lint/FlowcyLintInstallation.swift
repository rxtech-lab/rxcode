import CryptoKit
import Foundation

nonisolated struct LintVersion: Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]),
              min(a, b, c) >= 0, text == "\(a).\(b).\(c)" else { return nil }
        (major, minor, patch) = (a, b, c)
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

private nonisolated struct LintRelease: Decodable {
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
}

private nonisolated struct LintManifest: Decodable {
    struct Target: Decodable {
        let target: String
        let archive: String
        let sha256: String
    }

    let version: String
    let commit: String
    let catalog: String
    let targets: [Target]
}

private nonisolated struct LintHandshake: Decodable {
    let version: String
    let commit: String
    let catalog: String
    let target: String
    let `protocol`: Int
    let factVersion: Int
}

/// Installs immutable runner/helper pairs. Connections keep using their original
/// directory, even if a scan starts its helper after a new version is activated.
actor FlowcyLintInstallation {
    static let shared = FlowcyLintInstallation(override: ProcessInfo.processInfo.environment["FLOWCYLINT_PATH"])
    private let executableOverride: String?
    private let directory: URL
    private let publicKey: Data?
    private var installing = false
    private let fileManager = FileManager.default
    #if arch(arm64)
    static let target = "darwin-arm64"
    #else
    static let target = "darwin-amd64"
    #endif

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "FlowcyLint"),
         publicKey: Data? = nil, override: String? = nil) {
        self.executableOverride = override
        self.directory = directory
        let key = Bundle.main.object(forInfoDictionaryKey: "FlowcyLintPublicKey") as? String
        self.publicKey = publicKey ?? key.flatMap { Data(base64Encoded: $0) }
    }

    private var pointer: URL { directory.appending(path: "active") }

    func executable() throws -> URL {
        if let path = executableOverride,
           path.hasPrefix("/"), fileManager.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let name = try? String(contentsOf: pointer, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty, name != ".", name != "..", !name.contains("/") {
            let runner = directory.appending(path: name).appending(path: "flowcylint")
            if fileManager.isExecutableFile(atPath: runner.path) { return runner }
        }
        throw LintRunnerError(message: "Install flowcylint below, run make install in flowcy-lint, or set FLOWCYLINT_PATH to a local build.")
    }

    func install(progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        guard !installing else { throw LintRunnerError(message: "An installation is in progress.") }
        guard let publicKey, (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)) != nil else {
            throw LintRunnerError(message: "This build has no valid flowcylint release key. Run make install in flowcy-lint, then choose Retry.")
        }
        installing = true
        defer { installing = false }
        progress("Checking releases…")
        let repo = "rxtech-lab/flowcy-lint"
        let data = try await fetch("https://api.github.com/repos/\(repo)/releases?per_page=100")
        let releases = try JSONDecoder().decode([LintRelease].self, from: data)
        let versions = releases.filter { !$0.draft && !$0.prerelease && $0.tag_name.hasPrefix("v") }
            .compactMap { LintVersion(String($0.tag_name.dropFirst())) }.filter { $0.major == 1 }
        guard let version = versions.max() else {
            throw LintRunnerError(message: "No compatible flowcylint 1.x release was found.")
        }
        let base = "https://github.com/\(repo)/releases/download/v\(version)/"
        let manifest = try await fetch(base + "manifest.json")
        let signature = try await fetch(base + "manifest.sig")
        let target = try validate(manifest, signature: signature, version: version)
        progress("Downloading flowcylint \(version)…")
        let delegate = LintDownloadProgress(progress: progress)
        guard let url = URL(string: base + target.archive) else { throw URLError(.badURL) }
        let (file, response) = try await URLSession.shared.download(from: url, delegate: delegate)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        defer { try? fileManager.removeItem(at: file) }
        return try activate(file: file, manifest: manifest, signature: signature, version: version, progress: progress)
    }

    private func fetch(_ address: String) async throws -> Data {
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private func validate(_ data: Data, signature: Data, version: LintVersion) throws -> LintManifest.Target {
        guard let publicKey, try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
            .isValidSignature(signature, for: data) else {
            throw LintRunnerError(message: "The release signature is invalid.")
        }
        let manifest = try JSONDecoder().decode(LintManifest.self, from: data)
        let targets = Set(["darwin", "linux", "windows"].flatMap { ["\($0)-amd64", "\($0)-arm64"] })
        guard version.major == 1, manifest.version == version.description, !manifest.commit.isEmpty,
              !manifest.catalog.isEmpty, manifest.targets.count == targets.count,
              Set(manifest.targets.map(\.target)) == targets,
              let target = manifest.targets.first(where: { $0.target == Self.target }),
              target.archive == "flowcylint-\(Self.target).zip" else {
            throw LintRunnerError(message: "The release does not match this Mac or the selected version.")
        }
        return target
    }

    func activate(file: URL, manifest data: Data, signature: Data, version: LintVersion,
                  progress: @Sendable (String) -> Void) throws -> URL {
        let target = try validate(data, signature: signature, version: version)
        let manifest = try JSONDecoder().decode(LintManifest.self, from: data)
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        let size = try stream.seekToEnd()
        try stream.seek(toOffset: 0)
        var digest = SHA256()
        while let bytes = try stream.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            digest.update(data: bytes)
            progress("Verifying archive \(try stream.offset() * 100 / max(1, size))%")
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == target.sha256 else {
            throw LintRunnerError(message: "The archive checksum did not match the signed manifest.")
        }
        let name = "\(version)-\(UUID().uuidString)"
        let stage = directory.appending(path: name)
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: true)
        var activated = false
        defer { if !activated { try? fileManager.removeItem(at: stage) } }
        progress("Checking runner and Swift helper…")
        _ = try run(URL(filePath: "/usr/bin/ditto"), ["-x", "-k", file.path, stage.path])
        let runner = stage.appending(path: "flowcylint")
        let helper = stage.appending(path: "flowcylint-swift")
        let info = try JSONDecoder().decode(LintHandshake.self, from: run(runner, ["version"]))
        guard info.version == manifest.version, info.commit == manifest.commit, info.catalog == manifest.catalog,
              info.target == Self.target, info.protocol == 1, info.factVersion == 1,
              try String(decoding: run(helper, ["--version"]), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines) == "1" else {
            throw LintRunnerError(message: "Runner and Swift helper versions do not match this release.")
        }
        try Task.checkCancellation()
        try Data(name.utf8).write(to: pointer, options: .atomic)
        activated = true
        return runner
    }

    private func run(_ executable: URL, _ arguments: [String]) throws -> Data {
        let task = Process()
        let output = Pipe()
        task.executableURL = executable
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        try task.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw LintRunnerError(message: "\(executable.lastPathComponent) failed verification.")
        }
        return bytes
    }
}

private nonisolated final class LintDownloadProgress: NSObject, URLSessionDownloadDelegate {
    let progress: @Sendable (String) -> Void
    init(progress: @escaping @Sendable (String) -> Void) { self.progress = progress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite total: Int64) {
        let amount = total > 0 ? "\(totalBytesWritten * 100 / total)%" : "\(totalBytesWritten / 1024) KB"
        progress("Downloading flowcylint \(amount)…")
    }
}
