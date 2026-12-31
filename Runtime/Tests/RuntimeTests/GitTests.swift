import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

/// Serves a real repository over HTTP and requires a password.
private final class GitServer {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let remote: GitRemote
    private let process = Process()

    init() throws {
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for arguments in [
            ["init", "-q"],
            ["-c", "user.name=Test", "-c", "user.email=test@example.org", "-c", "commit.gpgsign=false",
             "commit", "-q", "--allow-empty", "-m", "Start"],
            ["clone", "-q", "--bare", ".", "../demo.git"],
        ] { _ = try Workspace.git(source, arguments) }
        let script = """
            import base64, http.server, os, subprocess, sys, urllib.parse
            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    allowed = (b"me:good token's", b"x-access-token:project-token")
                    good = ["Basic " + base64.b64encode(value).decode() for value in allowed]
                    if self.headers.get("Authorization") not in good:
                        self.send_response(401)
                        self.send_header("WWW-Authenticate", 'Basic realm="git"')
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    url = urllib.parse.urlsplit(self.path)
                    size = self.headers.get("Content-Length", "0")
                    env = dict(os.environ, GIT_PROJECT_ROOT=sys.argv[1], GIT_HTTP_EXPORT_ALL="1",
                               REMOTE_USER="me", PATH_INFO=url.path, QUERY_STRING=url.query,
                               REQUEST_METHOD=self.command, CONTENT_LENGTH=size,
                               CONTENT_TYPE=self.headers.get("Content-Type", ""))
                    data = subprocess.check_output(["git", "http-backend"], env=env, input=self.rfile.read(int(size)))
                    headers, body = data.split(b"\\r\\n\\r\\n", 1)
                    self.send_response(200)
                    for line in headers.decode().splitlines():
                        key, value = line.split(":", 1)
                        self.send_header(key, value.strip())
                    self.end_headers()
                    self.wfile.write(body)
                do_POST = do_GET
                def log_message(self, *args): pass
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            print(server.server_port, flush=True)
            server.serve_forever()
            """
        let output = Pipe()
        process.executableURL = Workspace.executable("python3")
        process.arguments = ["-c", script, root.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        remote = GitRemote(
            url: "http://127.0.0.1:\(port)/demo.git", scheme: "http", host: "127.0.0.1", port: port)
    }
    deinit {
        process.terminate()
        try? FileManager.default.removeItem(at: root)
    }
}

@Test(.enabled(if: Workspace.executable("python3") != nil && Workspace.executable("git") != nil))
func clonesWithSavedSignIn() throws {
    let server = try GitServer()
    // The apostrophe and space check that the saved path is quoted.
    let store = server.root.appendingPathComponent("it's saved")
    let cloner = GitCloner(git: try #require(Workspace.executable("git")), store: store)
    func clone(_ name: String, _ credential: RuntimeGitCredential? = nil, branch: String? = nil) throws
        -> (GitCloner.Outcome, URL)
    {
        let folder = server.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (
            try cloner.clone(server.remote, branch: branch, into: folder, id: UUID(), credential: credential), folder
        )
    }
    func saved() -> [URL] {
        (FileManager.default.enumerator(at: store, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { !$0.hasDirectoryPath }
    }
    #expect(try clone("first").0 == .denied)
    #expect(try clone("first", .init(username: "me", password: "wrong")).0 == .denied)
    #expect(saved().isEmpty)
    #expect(throws: RuntimeFailure.self) {
        try clone("first", .init(username: "me", password: "one\nquit=1"))
    }

    let good = RuntimeGitCredential(username: "me", password: "good token's")
    let (result, folder) = try clone("first", good)
    #expect(result == .cloned)
    let file = try #require(saved().first)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    // Later commands in the clone, such as an agent's fetch, are signed in too.
    _ = try Workspace.git(folder, ["fetch", "origin"])
    _ = try Workspace.git(folder, ["push", "origin", "HEAD:refs/heads/agent-work"])
    #expect(try Workspace.git(server.root.appendingPathComponent("demo.git"), ["rev-parse", "agent-work"])
        == Workspace.git(folder, ["rev-parse", "HEAD"]))
    let config = try String(contentsOf: folder.appendingPathComponent(".git/config"), encoding: .utf8)
    #expect(!config.contains("good token"))

    // The next repository on this host doesn't ask again.
    #expect(try clone("second").0 == .cloned)
    #expect(saved().count == 2)
    guard case .failed(let message) = try clone("third", good, branch: "missing").0 else {
        Issue.record("Expected a missing branch")
        return
    }
    #expect(message.contains("missing"))
}

@Test func failedCloneCanBeRetried() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    // Nothing listens on this port.
    let command = RuntimeCommand.clone(
        id: UUID(), repository: "https://127.0.0.1:9/demo.git", folder: "demo", branch: nil)
    let folder = f.root.appendingPathComponent("workspaces/demo")
    // Left behind by an earlier version.
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for _ in 0..<2 {
        let reply = try await f.send(command, from: key)
        #expect(reply.error?.contains("could not reach 127.0.0.1") == true)
        #expect(reply.gitAccess == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data().write(to: folder.appendingPathComponent("file"))
    #expect(try await f.send(command, from: key).error?.contains("already exists") == true)
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("file").path))
}

@Test(.enabled(if: Workspace.executable("ssh-keygen") != nil))
func createsOneRuntimeKey() throws {
    let store = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: store) }
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    let cloner = GitCloner(git: URL(fileURLWithPath: "/usr/bin/git"), store: store)
    let key = try #require(cloner.publicKey())
    #expect(key.hasPrefix("ssh-ed25519 "))
    #expect(!key.contains("\n"))
    #expect(cloner.publicKey() == key)
}

@Test func parsesRemotes() throws {
    let remote = try #require(GitRemote("https://Git.Example.org:8443/a/b.git"))
    #expect(remote.origin == "https://git.example.org:8443")
    #expect(GitRemote("ssh://git@github.com/a/b.git")?.usesSSH == true)
    for bad in [
        "http://github.com/a/b", "https://me@github.com/a/b", "https://me:pw@github.com/a/b",
        "ssh://-oProxyCommand=x/a", "file:///etc", "https://github.com/a?b",
    ] { #expect(GitRemote(bad) == nil) }
}

@Test func cloneCommandStaysCompatible() throws {
    enum Legacy: Codable, Equatable {
        case clone(id: UUID, repository: String, folder: String, branch: String?)
    }
    let old = Legacy.clone(id: UUID(), repository: "https://example.org/a", folder: "a", branch: nil)
    let decoded = try JSONDecoder().decode(RuntimeCommand.self, from: JSONEncoder().encode(old))
    guard case .clone(_, _, _, _, nil, nil) = decoded else {
        Issue.record("Expected no credential or Flowcy project")
        return
    }
    #expect(try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(decoded)) == old)
    let command = RuntimeCommand.clone(id: UUID(), repository: "https://example.org/a", folder: "a",
                                       branch: nil, flowcyProjectID: "board")
    let data = try JSONEncoder().encode(command)
    _ = try JSONDecoder().decode(Legacy.self, from: data)
    guard case .clone(_, _, _, _, nil, "board") = try JSONDecoder().decode(RuntimeCommand.self, from: data)
    else { Issue.record("Lost the selected Flowcy project"); return }
}

@Test func workspaceRepositoryIdentity() throws {
    let id = try #require(RuntimeWorkspace.repositoryID(for: "https://github.com/Team/App.git"))
    for origin in ["git@GitHub.com:team/app", "ssh://git@ssh.github.com:443/team/App.git/",
                   "https://user:password@github.com:443/team/app?token=hidden"] {
        #expect(RuntimeWorkspace.repositoryID(for: origin) == id)
    }
    for origin in ["https://github.com/fork/app", "https://git.example/team/app",
                   "https://github.com:8443/team/app", "https://github.com/team/other"] {
        #expect(RuntimeWorkspace.repositoryID(for: origin) != id)
    }
    #expect(RuntimeWorkspace.repositoryID(for: "git@git.example:team/sub/app.git")
        == RuntimeWorkspace.repositoryID(for: "https://git.example/team/sub/app"))
    #expect(RuntimeWorkspace.repositoryID(for: "/local/team/app") == nil)
    #expect(RuntimeWorkspace.repositoryID(for: "team/app") == nil)
    let legacy = RuntimeWorkspace(id: UUID(), path: "app", branch: nil, revision: nil, dirty: false)
    let data = try JSONEncoder().encode(legacy)
    #expect(try JSONDecoder().decode(RuntimeWorkspace.self, from: data) == legacy)
}

@Test func workspaceReportsCurrentOriginAndRetainsFlowcyLink() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let folder = fixture.root.appendingPathComponent("workspaces/app")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = try Workspace.git(folder, ["init", "-q"])
    _ = try Workspace.git(folder, ["remote", "add", "origin", "https://user:secret@github.com/team/app.git"])
    let project = UUID()
    let reply = try await fixture.runtime.execute(.link(id: project, folder: "app", flowcyProjectID: "board"))
    let workspace = try #require(reply.workspaces?.first)
    #expect(workspace.repositoryID == RuntimeWorkspace.repositoryID(for: "git@github.com:TEAM/app"))
    #expect(workspace.flowcyProjectID == "board")
    #expect(!String(decoding: try JSONEncoder().encode(workspace), as: UTF8.self).contains("secret"))
    _ = try Workspace.git(folder, ["remote", "set-url", "origin", "git@github.com:team/other"])
    let restarted = try Runtime(root: fixture.root)
    let listing = try await restarted.execute(.workspaces)
    #expect(listing.workspaces?.first?.repositoryID == RuntimeWorkspace.repositoryID(for: "https://github.com/team/other"))
    #expect(listing.workspaces?.first?.flowcyProjectID == "board")
}

@Test func githubRepositoryRestriction() throws {
    #expect(RuntimeGitHub.repository("https://GitHub.com:443/Team/Example.git/") == "team/example")
    for address in ["https://github.com.evil.test/a/b", "http://github.com/a/b",
                    "https://github.com:8000/a/b", "https://user@github.com/a/b",
                    "https://github.com/a/b?x", "https://github.com/a/..", "https://github.com/a/b/c",
                    "https://github.com/a/%2f", "ssh://git@github.com/a/b.git"] {
        #expect(RuntimeGitHub.repository(address) == nil)
    }
    let old = try JSONDecoder().decode(RuntimeGitCredential.self, from: Data(#"{"username":"me","password":"secret"}"#.utf8))
    #expect(old.appGrant == nil)
    #expect(old.expiresAt == nil)
}

@Test(.enabled(if: Workspace.executable("python3") != nil && Workspace.executable("git") != nil))
func gitHubCloneAndPushWithEitherSignIn() throws {
    let server = try GitServer()
    let store = server.root.appendingPathComponent("git-store")
    let wrapper = server.root.appendingPathComponent("local-git")
    // Substitute only the network destination and matching helper scope. The
    // cloner, Git, HTTP challenges, and branch updates run as in a real job.
    let script = """
        #!/usr/bin/env python3
        import os, sys
        assert sys.argv[-2] == 'https://github.com/org/demo.git'
        assert all('project-token' not in v and 'private-grant' not in v for v in sys.argv)
        args = [v.replace('credential.https://github.com.', 'credential.\(server.remote.origin).') for v in sys.argv[1:]]
        args[-2] = '\(server.remote.url)'
        os.execvp('git', ['git'] + args)
        """
    try Data(script.utf8).write(to: wrapper)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    let cloner = GitCloner(git: wrapper, store: store)
    let remote = try #require(GitRemote("https://github.com/org/demo.git"))
    for app in [false, true] {
        let id = UUID()
        let folder = try Workspace.folder(id.uuidString, under: server.root, create: true)
        let access = ProjectGitHub(store: store, id: id, repository: "org/demo")
        let credential = RuntimeGitCredential(username: "x-access-token", password: "project-token",
            appGrant: app ? "private-grant" : nil, expiresAt: app ? Date().timeIntervalSince1970 + 3600 : nil)
        #expect(try cloner.clone(remote, branch: nil, into: folder, id: id, credential: nil) == .denied)
        #expect(try cloner.clone(remote, branch: nil, into: folder, id: id, credential: credential) == .cloned)
        #expect(access.method == (app ? .flowcyApp : .personalToken))
        let config = try String(contentsOf: folder.appendingPathComponent(".git/config"), encoding: .utf8)
        #expect(!config.contains("project-token") && !config.contains("private-grant"))
        let branch = app ? "app" : "pat"
        _ = try Workspace.git(folder, ["push", "origin", "HEAD:refs/heads/" + branch])
        #expect(try Workspace.git(server.root.appendingPathComponent("demo.git"), ["rev-parse", branch])
            == Workspace.git(folder, ["rev-parse", "HEAD"]))
    }
}

@Test func githubWorkspaceAccessAndLegacyMigration() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    let id = UUID(), key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    let folder = try Workspace.folder("demo", under: f.root.appendingPathComponent("workspaces"), create: true)
    _ = try Workspace.git(folder, ["init", "-q"])
    _ = try Workspace.git(folder, ["remote", "add", "origin", "https://github.com/Org/Demo.git"])
    let store = f.root.appendingPathComponent("git")
    let old = store.appendingPathComponent(Data("https://github.com".utf8).runtimeDigest)
    try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
    let legacy = old.appendingPathComponent(id.uuidString)
    try Data("username=me\npassword=old-token\n".utf8).write(to: legacy)
    let linked = try await f.send(.link(id: id, folder: "demo"), from: key)
    #expect(linked.workspaces?.first?.githubMethod == .personalToken)
    let access = try #require(try await f.runtime.githubForJob(id, at: folder))
    #expect(access.repository == "org/demo")
    #expect(try Data(contentsOf: access.file) == Data(contentsOf: legacy))
    let change = RuntimeCommand.setGitHubAccess(id, repository: "org/demo",
        credential: .init(username: "x-access-token", password: "new-token", appGrant: "host-grant",
                          expiresAt: Date().timeIntervalSince1970 + 3600))
    let reply = try await f.send(change, from: key)
    #expect(reply.workspaces?.first?.githubMethod == .flowcyApp)
    #expect(!FileManager.default.fileExists(atPath: legacy.path))
    let raw = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
    #expect(!raw.contains("host-grant") && !raw.contains("new-token"))
    for file in try FileManager.default.contentsOfDirectory(at: access.client, includingPropertiesForKeys: nil) {
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("host-grant"))
    }
    _ = try Workspace.git(folder, ["remote", "set-url", "origin", "https://github.com/org/fork.git"])
    #expect(try await f.runtime.githubForJob(id, at: folder) == nil)
    #expect(try await f.send(change, from: key).error != nil)
    _ = try Workspace.git(folder, ["remote", "set-url", "origin", "https://github.com/org/demo.git"])
    let disconnect = RuntimeCommand.setGitHubAccess(id, repository: "org/demo", credential: nil)
    #expect(try await f.send(disconnect, from: key).workspaces?.first?.githubMethod == .automatic)
    #expect(try await f.runtime.githubForJob(id, at: folder) == nil)
    _ = try await f.runtime.execute(.grant(key.id, [.projects, .execute]))
    #expect(try await f.send(change, from: key).error == "Device lacks permission")
}

@Test(arguments: [false, true])
func githubProjectAgentCredentials(isolated: Bool) async throws {
    let expiry = Int(Date().timeIntervalSince1970 + 3600)
    let f = try Fixture(isolated: isolated, terminalAdapter: """
        #!/bin/sh
        case "$1" in
        github-token) grep -q host-grant || exit 1; echo '{"token":"renewed","expiresAt":\(expiry)}' ;;
        github-pr) test "$2" = org/demo && test -f "$3/credential" && echo pr-ready ;;
        *) exit 1 ;;
        esac
        """)
    defer { f.cleanup() }
    if isolated { try f.docker() }
    let id = UUID()
    let folder = try Workspace.folder("demo", under: f.root.appendingPathComponent("workspaces"), create: true)
    _ = try Workspace.git(folder, ["init", "-q"])
    _ = try Workspace.git(folder, ["remote", "add", "origin", "https://github.com/org/demo"])
    _ = try await f.runtime.execute(.link(id: id, folder: "demo"))
    _ = try f.client("opencode", """
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r new
        rpc_reply "$new" '{"sessionId":"s"}'
        read -r prompt
        test -f "$GH_CONFIG_DIR/hosts.yml" || exit 1
        grep -q 'version: "1"' "$GH_CONFIG_DIR/config.yml" || exit 1
        password=$(printf 'url=https://github.com/org/demo.git\\n\\n' | git credential fill | sed -n 's/^password=//p')
        test -n "$password" && grep -q "$password" "$GH_CONFIG_DIR/hosts.yml" || exit 1
        if command -v gh >/dev/null; then
            test "$(gh auth token --hostname github.com)" = "$password" || exit 1
        fi
        test "$(git flowcy-pr)" = pr-ready || exit 1
        case "$password" in renewed|personal) touch "$0.$password" ;; *) exit 1 ;; esac
        rpc_reply "$prompt" '{"stopReason":"end_turn"}'
        """)
    for credential in [RuntimeGitCredential(username: "me", password: "personal"),
                       .init(username: "x-access-token", password: "expiring", appGrant: "host-grant",
                             expiresAt: Date().timeIntervalSince1970 + 90)] {
        _ = try await f.runtime.execute(.setGitHubAccess(id, repository: "org/demo", credential: credential))
        let submission = RuntimeSubmission(workspace: id, provider: .opencode, prompt: "Test project")
        let reply = try await f.runtime.execute(.submit(submission))
        let run = try await f.wait(#require(reply.runs?.first?.id), for: .completed)
        let expected = credential.appGrant == nil ? "personal" : "renewed"
        #expect(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("opencode." + expected).path))
        let record = String(decoding: try JSONEncoder().encode(run), as: UTF8.self)
        #expect(!record.contains("host-grant") && !record.contains("expiring"))
    }
    if isolated {
        let line = try #require(f.dockerLog().first { $0.hasPrefix("run ") })
        #expect(line.contains("/client,readonly"))
        #expect(!line.contains("host-grant") && !line.contains("binding.json") && !line.contains("personal"))
    }
}
