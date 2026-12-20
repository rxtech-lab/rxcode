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
    static let shared = FlowcyLintInstallation()
    private static let repository = "rxtech-lab/flowcylint"
    // Local builds don't receive the public key from the archive workflow.
    private static let releaseKey = "YJQXNlsIInwMafMGPqVFaoyPbWGrnKPSi1RzMvK14bU="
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
         publicKey: Data? = nil) {
        self.directory = directory
        let key = Bundle.main.object(forInfoDictionaryKey: "FlowcyLintPublicKey") as? String ?? ""
        self.publicKey = publicKey ?? Data(base64Encoded: key.isEmpty ? Self.releaseKey : key)
    }

    private var pointer: URL { directory.appending(path: "active") }

    // Only use versioned pairs activated by the release installer. Legacy
    // local-* directories can remain on disk for any scans already in flight.
    private var activePair: (version: LintVersion, runner: URL)? {
        guard let name = try? String(contentsOf: pointer, encoding: .utf8) else { return nil }
        guard let version = managedVersion(name) else { return nil }
        let folder = directory.appending(path: name)
        let runner = folder.appending(path: "flowcylint")
        guard fileManager.isExecutableFile(atPath: runner.path),
              fileManager.isExecutableFile(atPath: folder.appending(path: "flowcylint-swift").path) else { return nil }
        return (version, runner)
    }

    var installedVersion: LintVersion? { activePair?.version }

    func executable() throws -> URL {
        guard let pair = activePair else {
            throw LintRunnerError(message: "RxCode verifies the signed GitHub release and installs the runner and Swift helper for this Mac.")
        }
        return pair.runner
    }

    static func latestCompatibleVersion(from data: Data) throws -> LintVersion {
        let releases = try JSONDecoder().decode([LintRelease].self, from: data)
        let versions = releases.filter { !$0.draft && !$0.prerelease && $0.tag_name.hasPrefix("v") }
            .compactMap { LintVersion(String($0.tag_name.dropFirst())) }.filter { $0.major == 1 }
        guard let version = versions.max() else {
            throw LintRunnerError(message: "No compatible Flowcy Lint 1.x release was found on GitHub.")
        }
        return version
    }

    private func managedVersion(_ name: String) -> LintVersion? {
        let parts = name.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let version = LintVersion(String(parts[0])), version.major == 1,
              UUID(uuidString: String(parts[1])) != nil else { return nil }
        return version
    }

    /// Only remove release directories owned by this installer. Keep local builds and policies.
    func remove() throws {
        guard !installing else { throw LintRunnerError(message: "An installation is in progress.") }
        guard let activePair else { return }
        let current = activePair.runner.deletingLastPathComponent().lastPathComponent
        let entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let releases = entries.filter { managedVersion($0.lastPathComponent) != nil }
        // Remove old releases first so a failed cleanup leaves the current version usable.
        for url in releases where url.lastPathComponent != current { try fileManager.removeItem(at: url) }
        try fileManager.removeItem(at: directory.appending(path: current))
        try fileManager.removeItem(at: pointer)
    }

    func latestVersion() async throws -> LintVersion {
        let data = try await fetch("https://api.github.com/repos/\(Self.repository)/releases?per_page=100")
        return try Self.latestCompatibleVersion(from: data)
    }

    @discardableResult
    func install(version requested: LintVersion? = nil,
                 progress: @escaping @Sendable (String) -> Void) async throws -> LintVersion {
        guard !installing else { throw LintRunnerError(message: "An installation is in progress.") }
        guard let publicKey, (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)) != nil else {
            throw LintRunnerError(message: "This copy of RxCode has no valid Flowcy Lint release key. Update RxCode and try again.")
        }
        installing = true
        defer { installing = false }
        let title = requested.map { "Flowcy Lint v\($0)" } ?? "Flowcy Lint"
        return try await DownloadCenter.track(title, kind: .component) { item in
            try await self.download(version: requested, item: item, progress: progress)
        }
    }

    private func download(version requested: LintVersion?, item: UUID,
                          progress: @escaping @Sendable (String) -> Void) async throws -> LintVersion {
        let version: LintVersion
        if let requested {
            version = requested
        } else {
            progress("Checking releases…")
            version = try await latestVersion()
        }
        if let current = activePair, current.version >= version { return current.version }
        let base = "https://github.com/\(Self.repository)/releases/download/v\(version)/"
        let manifest = try await fetch(base + "manifest.json")
        let signature = try await fetch(base + "manifest.sig")
        let target = try validate(manifest, signature: signature, version: version)
        progress("Downloading Flowcy Lint \(version)…")
        guard let url = URL(string: base + target.archive) else { throw URLError(.badURL) }
        let downloader = BinaryArchiveDownloader(configuration: .ephemeral) { update in
            DownloadCenter.update(item, phase: .downloading, receivedBytes: update.downloadedBytes,
                                  totalBytes: update.expectedBytes)
        }
        let (file, response) = try await downloader.download(from: url)
        defer { try? fileManager.removeItem(at: file) }
        try checkResponse(response)
        try Task.checkCancellation()
        DownloadCenter.update(item, phase: .installing)
        _ = try activate(file: file, manifest: manifest, signature: signature, version: version, progress: progress)
        return version
    }

    private func fetch(_ address: String) async throws -> Data {
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let (data, response) = try await URLSession.shared.data(for: request)
        try checkResponse(response)
        return data
    }

    private func checkResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw LintRunnerError(message: "GitHub returned HTTP \(http.statusCode) while fetching Flowcy Lint. Try again later.")
        }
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
