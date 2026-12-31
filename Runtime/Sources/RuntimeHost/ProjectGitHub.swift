import Foundation
import RuntimeProtocol

/// Only the client directory is mounted in jobs. The renewable grant stays on the host.
struct ProjectGitHub: Sendable {
    struct Binding: Codable, Equatable {
        let repository: String
        let appGrant: String?
        let expiresAt: TimeInterval?
    }

    let store: URL
    let id: UUID
    let repository: String
    var directory: URL { store.appendingPathComponent("github-" + id.uuidString, isDirectory: true) }
    var client: URL { directory.appendingPathComponent("client", isDirectory: true) }
    var file: URL { client.appendingPathComponent("credential") }
    private var metadata: URL { directory.appendingPathComponent("binding.json") }
    private var legacy: URL {
        store.appendingPathComponent(Data("https://github.com".utf8).runtimeDigest).appendingPathComponent(id.uuidString)
    }

    var binding: Binding? {
        guard let data = try? Data(contentsOf: metadata),
              let saved = try? JSONDecoder().decode(Binding.self, from: data), saved.repository == repository
        else { return nil }
        return saved
    }

    var method: RuntimeGitHubMethod {
        if let binding { return binding.appGrant == nil ? .personalToken : .flowcyApp }
        return FileManager.default.fileExists(atPath: legacy.path) ? .personalToken : .automatic
    }

    func migrateLegacyToken() throws {
        guard !FileManager.default.fileExists(atPath: metadata.path),
              let text = try? String(contentsOf: legacy, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n")
        guard lines.count == 2, lines[0].hasPrefix("username="), lines[1].hasPrefix("password=") else { return }
        try save(.init(username: String(lines[0].dropFirst(9)), password: String(lines[1].dropFirst(9))), migrating: true)
    }

    func save(_ credential: RuntimeGitCredential, migrating: Bool = false) throws {
        let content = try GitCloner.content(credential)
        if let grant = credential.appGrant {
            guard !grant.isEmpty, grant.utf8.count <= 8192, credential.username == "x-access-token",
                  let expires = credential.expiresAt, expires > Date().timeIntervalSince1970,
                  expires <= Date().timeIntervalSince1970 + 7200
            else { throw RuntimeFailure("Reconnect the Flowcy GitHub App.") }
        } else if credential.expiresAt != nil {
            throw RuntimeFailure("Missing GitHub App authorization.")
        }
        let saved = Binding(repository: repository, appGrant: credential.appGrant, expiresAt: credential.expiresAt)
        let token = String(decoding: try JSONEncoder().encode(credential.password), as: UTF8.self)
        let hosts = "github.com:\n    oauth_token: \(token)\n    git_protocol: https\n"
        let fm = FileManager.default
        try fm.createDirectory(at: client, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Replace files atomically inside a directory mount so running jobs see renewed tokens.
        func write(_ data: Data, _ url: URL) throws {
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        try write(content, file)
        // gh tries to migrate unversioned configurations by querying the
        // current user and writing to the read-only mount. App tokens have no user.
        try write(Data("version: \"1\"\n".utf8), client.appendingPathComponent("config.yml"))
        try write(Data(hosts.utf8), client.appendingPathComponent("hosts.yml"))
        try write(JSONEncoder().encode(saved), metadata)
        if !migrating, fm.fileExists(atPath: legacy.path) { try fm.removeItem(at: legacy) }
    }

    func remove() throws {
        for url in [directory, legacy] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Override a stale checkout helper or a global GitHub login only for this job.
    func configure(_ environment: inout [String: String], adapter: URL?) {
        environment["GH_TOKEN"] = nil
        environment["GITHUB_TOKEN"] = nil
        environment["GH_CONFIG_DIR"] = client.path
        environment["GH_HOST"] = "github.com"
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        var config = GitCloner.configuration(for: "https://github.com", file: file)
        if let adapter {
            config.append("alias.flowcy-pr=!\(GitCloner.quoted(adapter.path)) github-pr \(repository) \(GitCloner.quoted(client.path))")
        }
        var index = Int(environment["GIT_CONFIG_COUNT"] ?? "") ?? 0
        for entry in config {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            environment["GIT_CONFIG_KEY_\(index)"] = String(entry[..<equals])
            environment["GIT_CONFIG_VALUE_\(index)"] = String(entry[entry.index(after: equals)...])
            index += 1
        }
        environment["GIT_CONFIG_COUNT"] = String(index)
    }

    var instructions: String {
        """

        GitHub access is configured for \(repository). Use git push for branches. To open a pull request
        after pushing, run git flowcy-pr with a JSON object on stdin containing title, head, base and optional
        body and draft. This works without gh. Never print or copy credentials. Respect the user's requested scope.
        """
    }

    @concurrent static func renew(_ binding: Binding, adapter: URL) async throws -> RuntimeGitCredential {
        struct Response: Decodable { let token: String; let expiresAt: TimeInterval }
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = adapter
        process.arguments = ["github-token"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(binding))
        try input.fileHandleForWriting.close()
        let data = try output.fileHandleForReading.readToEnd()
        guard Runtime.wait(for: process), let data else { throw RuntimeFailure("GitHub renewal failed.") }
        let response = try JSONDecoder().decode(Response.self, from: data)
        return .init(username: "x-access-token", password: response.token, appGrant: binding.appGrant,
                     expiresAt: response.expiresAt)
    }
}

extension Runtime {
    func github(_ id: UUID, _ repository: String) -> ProjectGitHub {
        ProjectGitHub(store: root.appendingPathComponent("git"), id: id, repository: repository)
    }

    func workspaceInfo(_ id: UUID, _ url: URL) -> RuntimeWorkspace {
        var info = Workspace.info(id: id, root: url, flowcyProjectID: state.flowcyProjectIDs?[id])
        if let repo = info.githubRepository { info.githubMethod = github(id, repo).method }
        return info
    }

    func setGitHubAccess(_ id: UUID, repository: String, credential: RuntimeGitCredential?) throws {
        let folder = try folder(id)
        guard let origin = try? Workspace.git(folder, ["config", "--local", "--get", "remote.origin.url"]),
              RuntimeGitHub.repository(origin) == repository else {
            throw RuntimeFailure("The GitHub repository changed. Refresh the project and try again.")
        }
        guard !runs.values.contains(where: { $0.submission.workspace == id && $0.phase.active }) else {
            throw RuntimeFailure("Wait for active project runs to finish before changing GitHub access.")
        }
        let access = github(id, repository)
        if let credential {
            guard credential.appGrant == nil || serviceAdapter != nil else { throw RuntimeFailure("Update the runtime first.") }
            try access.save(credential)
        } else {
            try access.remove()
        }
    }

    func githubForJob(_ id: UUID?, at directory: URL) throws -> ProjectGitHub? {
        guard let id, let origin = try? Workspace.git(directory, ["config", "--local", "--get", "remote.origin.url"]),
              let repo = RuntimeGitHub.repository(origin) else { return nil }
        let access = github(id, repo)
        try access.migrateLegacyToken()
        return access.binding == nil ? nil : access
    }

    /// Recheck the binding after each suspension. A stopped job cannot overwrite a replacement sign-in.
    func refreshGitHub(_ access: ProjectGitHub, job: UUID, adapter: URL) async throws -> TimeInterval {
        guard let binding = access.binding, let expiry = binding.expiresAt else { throw RuntimeFailure("Missing GitHub grant.") }
        let delay = expiry - Date().timeIntervalSince1970 - 300
        guard delay <= 0 else { return delay }
        let fresh = try await ProjectGitHub.renew(binding, adapter: adapter)
        try Task.checkCancellation()
        guard processes[job] != nil, let current = access.binding, current.appGrant == binding.appGrant else {
            throw CancellationError()
        }
        if current == binding { try access.save(fresh) }
        return max(60, (access.binding?.expiresAt ?? expiry) - Date().timeIntervalSince1970 - 300)
    }
}
