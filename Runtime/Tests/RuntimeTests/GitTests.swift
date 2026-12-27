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
        _ = try Workspace.git(root.appendingPathComponent("demo.git"), ["update-server-info"])
        let script = """
            import base64, functools, http.server, sys
            class Handler(http.server.SimpleHTTPRequestHandler):
                def do_GET(self):
                    good = "Basic " + base64.b64encode(b"me:good token's").decode()
                    if self.headers.get("Authorization") == good: return super().do_GET()
                    self.send_response(401)
                    self.send_header("WWW-Authenticate", 'Basic realm="git"')
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                def log_message(self, *args): pass
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=sys.argv[1]))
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
    guard case .clone(_, _, _, _, nil) = decoded else {
        Issue.record("Expected no credential")
        return
    }
    #expect(try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(decoded)) == old)
}
