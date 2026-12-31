import Foundation
import RuntimeProtocol

struct GitRemote {
    let url: String
    let host: String
    /// Scheme, host and port, as Git matches them in `credential.<url>` settings.
    let origin: String
    let usesSSH: Bool

    init?(_ address: String) {
        guard let url = URL(string: address), let scheme = url.scheme, ["https", "ssh"].contains(scheme),
            let host = url.host?.lowercased(), !host.isEmpty, !host.hasPrefix("-"),
            url.password == nil, url.query == nil, url.fragment == nil, scheme != "https" || url.user == nil
        else { return nil }
        self.init(url: address, scheme: scheme, host: host, port: url.port)
    }

    init(url: String, scheme: String, host: String, port: Int?) {
        self.url = url
        self.host = host
        origin = "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
        usesSSH = scheme == "ssh"
    }
}

/// Clones with the Linux user's own Git setup first, then with sign-ins saved by RxCode.
///
/// Sign-ins are files that only this Linux user can read. The clone's own Git
/// configuration points at them, so agents working there can fetch and push too.
struct GitCloner: Sendable {
    enum Outcome: Equatable {
        case cloned
        case denied
        case failed(String)
    }
    private enum Failure { case denied, unknownHost, other(String) }

    let git: URL
    /// Holds the saved sign-ins and the SSH key of this runtime.
    let store: URL

    func clone(
        _ remote: GitRemote, branch: String?, into folder: URL, id: UUID, credential: RuntimeGitCredential?
    ) throws -> Outcome {
        try Self.makePrivate(store)
        func attempt(_ config: [String] = []) throws -> Failure? {
            try run(remote, branch: branch, into: folder, config: config)
        }
        func outcome(_ failure: Failure?) -> Outcome {
            switch failure {
            case nil: .cloned
            case .denied: .denied
            case .unknownHost: .failed("The identity of \(remote.host) could not be verified. Check its SSH host key on the runtime.")
            case .other(let message): .failed(message)
            }
        }
        if remote.usesSSH {
            let trust = "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
            var failure = try attempt()
            // A new server knows no hosts. A host key that changed is still refused.
            if case .unknownHost = failure { failure = try attempt(["core.sshCommand=" + trust]) }
            if case .denied = failure, publicKey() != nil {
                failure = try attempt(["core.sshCommand=\(trust) -i \(Self.quoted(key.path))"])
                if failure == nil { try Data().write(to: Self.marker(id, in: store)) }
            }
            return outcome(failure)
        }
        if let repository = RuntimeGitHub.repository(remote.url) {
            // Never fall back to a different project's GitHub sign-in.
            guard let credential else { return outcome(try attempt()) }
            let access = ProjectGitHub(store: store, id: id, repository: repository)
            var success = false
            defer { if !success { try? access.remove() } }
            try access.save(credential)
            let result = outcome(try attempt(Self.configuration(for: remote.origin, file: access.file)))
            success = result == .cloned
            return result
        }
        guard credential?.appGrant == nil else { throw RuntimeFailure("Choose a GitHub HTTPS repository.") }
        let saved = store.appendingPathComponent(Data(remote.origin.utf8).runtimeDigest, isDirectory: true)
        let file = saved.appendingPathComponent(id.uuidString)
        if let credential {
            let result = outcome(try attempt(save(credential, to: file, for: remote)))
            if result != .cloned { try? FileManager.default.removeItem(at: file) }
            return result
        }
        let failure = try attempt()
        guard case .denied = failure, let latest = Self.latest(in: saved) else { return outcome(failure) }
        let result = outcome(try attempt(save(Data(contentsOf: latest), to: file, for: remote)))
        if result != .cloned { try? FileManager.default.removeItem(at: file) }
        return result
    }

    // MARK: - Sign-ins

    static func content(_ credential: RuntimeGitCredential) throws -> Data {
        let values = [credential.username, credential.password]
        // One line per value is Git's own credential format.
        guard values.allSatisfy({ value in
            !value.isEmpty && value.utf8.count <= 4096
                && !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
        }) else { throw RuntimeFailure("Enter a username and an access token.") }
        return Data("username=\(values[0])\npassword=\(values[1])\n".utf8)
    }

    private func save(_ credential: RuntimeGitCredential, to file: URL, for remote: GitRemote) throws -> [String] {
        try save(Self.content(credential), to: file, for: remote)
    }

    /// Returns the Git configuration that reads the saved file.
    private func save(_ content: Data, to file: URL, for remote: GitRemote) throws -> [String] {
        try Self.makePrivate(file.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: file)
        guard FileManager.default.createFile(
            atPath: file.path, contents: content, attributes: [.posixPermissions: 0o600])
        else { throw RuntimeFailure("Could not save the Git sign-in on the runtime.") }
        return Self.configuration(for: remote.origin, file: file)
    }

    static func configuration(for origin: String, file: URL) -> [String] {
        let helper = "credential.\(origin).helper="
        // The empty entry keeps this sign-in out of any other credential helper on the server.
        return [helper, helper + "!f() { test \"$1\" = get && cat \(Self.quoted(file.path)); }; f"]
    }

    private static func latest(in folder: URL) -> URL? {
        let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        func date(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? .distantPast
        }
        return files?.max { date($0) < date($1) }
    }

    /// Exists when a project was cloned with this runtime's key. The project's own Git
    /// configuration says so too, but agents can edit that.
    static func marker(_ id: UUID, in store: URL) -> URL {
        store.appendingPathComponent(id.uuidString + ".ssh")
    }

    private var key: URL { store.appendingPathComponent("id_ed25519") }

    /// Creates this runtime's key when it is first needed. Nil if OpenSSH is missing.
    func publicKey() -> String? {
        let file = key.appendingPathExtension("pub")
        if !FileManager.default.fileExists(atPath: file.path), let tool = Workspace.executable("ssh-keygen") {
            let process = Process()
            process.executableURL = tool
            process.arguments = [
                "-q", "-t", "ed25519", "-N", "", "-C", "rxcode@" + ProcessInfo.processInfo.hostName, "-f", key.path,
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            guard Runtime.wait(for: process) else { return nil }
        }
        return (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makePrivate(_ folder: URL) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Git

    private func run(_ remote: GitRemote, branch: String?, into folder: URL, config: [String]) throws -> Failure? {
        let process = Process()
        process.executableURL = git
        process.currentDirectoryURL = folder
        process.arguments =
            ["--no-pager", "-c", "core.fsmonitor=false", "clone"] + config.flatMap { ["--config", $0] }
            + (branch.map { ["--branch", $0] } ?? []) + ["--", remote.url, "."]
        // The C locale keeps the messages below recognizable.
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "true", "SSH_ASKPASS_REQUIRE": "never", "LC_ALL": "C"]
        ) { _, value in value }
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        defer {
            try? errors.fileHandleForReading.close()
            Runtime.release(process)
        }
        // Git can end before its output does, when SSH leaves a shared connection open.
        var data = Data()
        var success: Bool?
        while success == nil {
            success = Runtime.succeeded(process)
            while let part = ModelProbe.read(
                errors.fileHandleForReading.fileDescriptor, until: .now.addingTimeInterval(0.05))
            { data = Data((data + part).suffix(65536)) }
            if success == nil { Thread.sleep(forTimeInterval: 0.02) }
        }
        guard success != true else { return nil }
        return Self.failure(String(decoding: data, as: UTF8.self), remote: remote, branch: branch)
    }

    /// Git's own text stays on the server, because remotes can put anything in it.
    private static func failure(_ text: String, remote: GitRemote, branch: String?) -> Failure {
        func has(_ parts: String...) -> Bool {
            parts.contains { text.range(of: $0, options: .caseInsensitive) != nil }
        }
        if has("could not resolve host", "connection refused", "connection timed out", "failed to connect", "network is unreachable") {
            return .other("The runtime could not reach \(remote.host). Check the address and the server's network.")
        }
        if has("host key verification failed") { return .unknownHost }
        if let branch, has("remote branch \(branch) not found") {
            return .other("The repository has no branch named \(branch).")
        }
        // Hosts report a private repository as missing when the account can't see it.
        if has(
            "could not read username", "could not read password", "terminal prompts disabled",
            "authentication failed", "access denied", "permission denied (", "repository not found",
            "returned error: 401", "returned error: 403", "returned error: 404")
            || text.range(of: "repository '.*' not found", options: .regularExpression) != nil
        {
            return .denied
        }
        return .other("Git could not clone this repository on the runtime. Check the address and free disk space.")
    }
}

extension Runtime {
    /// Returns a reply only if the host wants a sign-in first.
    func clone(
        _ id: UUID, repository: String, folder name: String, branch: String?, credential: RuntimeGitCredential?
    ) async throws -> RuntimeReply? {
        guard let remote = GitRemote(repository), state.folders[id] == nil, !cloning.contains(id),
            branch?.first != "-", credential == nil || !remote.usesSSH,
            credential?.appGrant == nil || (serviceAdapter != nil && RuntimeGitHub.repository(repository) != nil)
        else { throw RuntimeFailure("Invalid clone request") }
        guard let git = Workspace.executable("git") else { throw RuntimeFailure("Git is unavailable") }
        let folder = try Workspace.emptyFolder(name, under: workspaces)
        cloning.insert(id)
        defer { cloning.remove(id) }
        let cloner = GitCloner(git: git, store: root.appendingPathComponent("git", isDirectory: true))
        let result: GitCloner.Outcome
        do {
            result = try await Task.detached {
                try cloner.clone(remote, branch: branch, into: folder, id: id, credential: credential)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        guard result != .cloned else { return nil }
        // Leave nothing behind, so the same folder name works on the next try.
        try? FileManager.default.removeItem(at: folder)
        if case .failed(let message) = result { throw RuntimeFailure(message) }
        var reply = RuntimeReply(
            error: "\(remote.host) refused access to this repository. Sign in to Git on the runtime, then try again.")
        reply.gitAccess = RuntimeGitAccess(
            host: remote.host, publicKey: remote.usesSSH ? cloner.publicKey() : nil, usesSSH: remote.usesSSH)
        return reply
    }
}
