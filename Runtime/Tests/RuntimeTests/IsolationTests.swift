import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

extension Fixture {
    /// Logs each command. `run` and `exec` start the program without a container.
    func docker(info: String = "echo name=seccomp", hasImage: Bool = true) throws {
        if hasImage { try Data().write(to: root.appendingPathComponent("image")) }
        _ = try client(
            "docker",
            """
            here=$(dirname "$0")
            echo "$*" >> "$here/docker.log"
            case "$1" in
            info) \(info) ;;
            image) test -f "$here/image" ;;
            pull) sleep 0.3; touch "$here/image" ;;
            ps) echo old1; echo old2 ;;
            run)
                while [ "$1" != "\(RuntimeIsolation.defaultImage)" ]; do shift; done
                shift
                exec "$@" ;;
            exec)
                while [ "${1#rxcode-}" = "$1" ]; do shift; done
                shift
                exec "$@" ;;
            esac
            """)
    }

    func dockerLog() -> [String] {
        ((try? String(contentsOf: root.appendingPathComponent("docker.log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    func agent(_ provider: RuntimeProvider = .opencode) async throws -> RuntimeAgent {
        let agent = RuntimeAgent(id: UUID(), name: "Test", instructions: "", provider: provider, model: nil)
        _ = try await runtime.execute(.saveAgent(agent))
        return agent
    }

    func start(_ agent: RuntimeAgent) async throws -> UUID {
        let reply = try await runtime.execute(
            .submit(.init(agent: agent.id, provider: agent.provider, prompt: "hello")))
        return try #require(reply.runs?.first?.id)
    }
}

private let session = """
    \(Fixture.rpcReply)
    read -r init
    rpc_reply "$init" '{}'
    read -r new
    rpc_reply "$new" '{"sessionId":"s"}'
    read -r prompt
    """

@Test func jobsRunInDockerByDefault() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker(hasImage: false)
    _ = try f.client("opencode", session + "\nrpc_reply \"$prompt\" '{\"stopReason\":\"end_turn\"}'")
    let agent = try await f.agent()
    let id = try await f.start(agent)
    let run = try await f.wait(id, for: .completed)
    #expect(run.failure == nil)
    // The first job waits for the download and says so.
    #expect(run.events.contains { $0.kind == .tool && $0.text.contains(RuntimeIsolation.defaultImage) })

    let log = f.dockerLog()
    #expect(log.contains("rm --force old1 old2"))
    #expect(log.contains("pull --quiet \(RuntimeIsolation.defaultImage)"))
    let command = try #require(log.first { $0.hasPrefix("run ") })
    let name = "rxcode-" + id.uuidString.lowercased()
    for part in [
        "--name \(name) ", "--user \(getuid()):\(getgid()) ", "--cap-drop=ALL", "no-new-privileges", "--pull=never",
        "agents/\(agent.id.uuidString),target=", "/opencode,readonly", "target=/etc/passwd,readonly",
    ] { #expect(command.contains(part), "\(part)") }
    // Neither the runtime's identity nor Docker itself is within reach.
    #expect(!command.contains("source=\(f.root.path),"))
    #expect(!command.contains("docker.sock"))

    _ = try await f.runtime.execute(.isolate(false, image: nil))
    _ = try await f.wait(try await f.start(agent), for: .completed)
    #expect(f.dockerLog().filter { $0.hasPrefix("run ") }.count == 1)
    let restarted = try Runtime(root: f.root, providerDirectory: f.root)
    #expect(try await restarted.execute(.status).status?.isolation?.enabled == false)
}

@Test func refusesJobsWithoutDocker() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    _ = try f.client("opencode", "touch \"$0.started\"")
    let agent = try await f.agent()
    let missing = try await f.wait(try await f.start(agent), for: .failed)
    #expect(missing.failure?.contains("isn't installed") == true)
    try f.docker(info: "exit 1")
    let stopped = try await f.wait(try await f.start(agent), for: .failed)
    #expect(stopped.failure?.contains("isn't running") == true)
    let status = try await f.runtime.execute(.status).status?.isolation
    #expect(status == RuntimeIsolation(docker: .unreachable))
    #expect(status?.blocksJobs == true)
    #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("opencode.started").path))
}

@Test func personalChatResumesAfterDockerRecovers() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker(info: "exit 1")
    _ = try f.client("claude", """
        case "$*" in *"--resume saved"*) ;; *) exit 1 ;; esac
        read -r prompt
        echo '{"type":"system","subtype":"init","session_id":"saved"}'
        echo '{"type":"result","is_error":false,"session_id":"saved"}'
        """)
    let agent = try await f.agent(.claude)
    var first = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "First"))
    first.conversationID = first.id
    first.phase = .completed
    first.session = "saved"
    try await f.runtime.persist(first)
    let next = RuntimeSubmission(agent: agent.id, parent: first.id, provider: .claude,
                                 prompt: "Second", conversationID: first.id)
    let accepted = try #require(try await f.runtime.execute(.submit(next)).runs?.first)
    var failed = try await f.wait(accepted.id, for: .failed)
    #expect(failed.failure?.contains("Docker") == true)
    #expect(failed.session == first.session)
    #expect(failed.agentReadAt == nil)
    #expect(!f.dockerLog().contains { $0.hasPrefix("run ") })

    // A host upgrading with an existing failure has no session on its last turn.
    failed.session = nil
    try await f.runtime.persist(failed)
    let restarted = try Runtime(root: f.root, providerDirectory: f.root)
    let history = try await restarted.execute(.history(first.id, after: failed.id, event: 0, limit: 16))
    #expect(history.runs?.last?.session == first.session)
    #expect(history.runs?.last?.phase == .failed)
    try f.docker()
    let retry = RuntimeSubmission(agent: agent.id, parent: failed.id, provider: .claude,
                                  prompt: "Third", conversationID: first.id)
    let resumed = try #require(try await restarted.execute(.submit(retry)).runs?.first)
    let result = try await f.wait(resumed.id, for: .completed, on: restarted)
    #expect(result.conversationID == first.id)
    #expect(result.session == "saved")
    #expect(f.dockerLog().filter { $0.hasPrefix("run ") }.count == 1)
}

@Test func failedJobsOnlyInheritTheSamePersonalSession() {
    let agent = UUID()
    var parent = RuntimeRun(submission: .init(agent: agent, provider: .codex, prompt: "Voice call"))
    parent.voiceCall = true
    parent.conversationID = parent.id
    parent.phase = .completed
    parent.session = "saved"
    parent.account = UUID()
    var failed = RuntimeRun(submission: .init(agent: agent, parent: parent.id, provider: .codex, prompt: "Next"))
    failed.phase = .failed
    failed.account = parent.account
    failed.conversationID = parent.id
    var otherAccount = failed
    otherAccount.account = UUID()
    var otherChat = failed
    otherChat.conversationID = UUID()
    var read = failed
    read.agentReadAt = .now
    var automation = failed
    automation.automationID = UUID()
    for var turn in [otherAccount, otherChat, read, automation] {
        turn.recoverPersonalSession(after: parent)
        #expect(turn.session == nil)
    }
    var afterCall = failed
    afterCall.recoverPersonalSession(after: parent)
    #expect(afterCall.session == parent.session)
    failed.session = "new"
    failed.recoverPersonalSession(after: parent)
    #expect(failed.session == "new")
}

@Test func interruptRemovesTheContainer() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker(info: "echo name=rootless")
    _ = try f.client("opencode", session + "\nread -r forever")
    let id = try await f.start(try await f.agent())
    for _ in 0..<200 where try await f.wait(id, for: .running).session == nil {
        try await Task.sleep(for: .milliseconds(30))
    }
    _ = try await f.runtime.execute(.interrupt(id))
    let removal = "rm --force rxcode-" + id.uuidString.lowercased()
    for _ in 0..<100 where !f.dockerLog().contains(removal) { try await Task.sleep(for: .milliseconds(30)) }
    #expect(f.dockerLog().contains(removal))
    // Rootless Docker maps its root user to this one.
    #expect(f.dockerLog().contains { $0.hasPrefix("run ") && $0.contains("--user 0:0 ") })
}

@Test func interruptWhileDockerGetsReady() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker(info: "sleep 0.5; echo ok")
    _ = try f.client("opencode", session)
    let id = try await f.start(try await f.agent())
    _ = try await f.runtime.execute(.interrupt(id))
    try await Task.sleep(for: .seconds(1))
    #expect(try await f.wait(id, for: .interrupted).failure == nil)
    #expect(!f.dockerLog().contains { $0.hasPrefix("run ") })
}

#if os(Linux)
    /// The Docker check repeats while a device is connected. Each command used to leave a
    /// pipe open, until the runtime couldn't start Docker anymore.
    @Test func repeatedCommandsCloseTheirPipes() async throws {
        let f = try Fixture(isolated: true)
        defer { f.cleanup() }
        try f.docker()
        func pipes() throws -> Int {
            try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").filter {
                (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/" + $0))?.hasPrefix("pipe:") == true
            }.count
        }
        let before = try pipes()
        for _ in 0..<150 {
            #expect(await f.runtime.checkDocker() != nil)
            _ = try Workspace.git(f.root, ["--version"])
        }
        // Parallel recovery tests launch replacement clients while the SDK
        // retains the old processes for its 1.5-second termination grace period.
        // Measure persistent growth after that cleanup, keeping the same limit.
        let deadline = ContinuousClock.now + .seconds(3)
        var growth = try pipes() - before
        while growth >= 100, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            growth = try pipes() - before
        }
        #expect(growth < 100)
    }
#endif

@Test func isolationNeedsMaintenancePermission() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    #expect(try await f.send(.isolate(true, image: "ghcr.io/me/tools:1"), from: key).error == nil)
    #expect(try await f.send(.status, from: key).status?.isolation?.image == "ghcr.io/me/tools:1")
    for image in ["", "--privileged", "a b"] {
        #expect(try await f.send(.isolate(true, image: image), from: key).error != nil)
    }
    _ = try await f.runtime.execute(.grant(key.id, [.status, .projects, .execute, .agents]))
    #expect(try await f.send(.isolate(false, image: nil), from: key).error != nil)
}

@Test func containerOptions() throws {
    #expect(Container.Mount("/a,b", at: "/c:d").option == "type=bind,\"source=/a,b\",target=/c:d,readonly")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/opt/agent")
    process.arguments = ["acp"]
    process.environment = ["API_KEY": "secret-value", "DOCKER_HOST": "x", "LD_PRELOAD": "y", "HOME": "/other"]
    let engine = Container.Engine(docker: URL(fileURLWithPath: "/usr/bin/docker"), image: "image", user: "1:1")
    Container(engine: engine, name: "n", runtime: "r", home: "/home/u", mounts: []).wrap(process)
    let arguments = process.arguments ?? []
    #expect(arguments.suffix(5) == ["--env", "API_KEY", "image", "/opt/agent", "acp"])
    #expect(arguments.contains("HOME=/home/u"))
    #expect(!arguments.contains { $0.contains("secret-value") || $0.contains("DOCKER_HOST") || $0.contains("LD_") })
    #expect(process.environment?["API_KEY"] == "secret-value")
    #expect(process.environment?["LD_PRELOAD"] == ProcessInfo.processInfo.environment["LD_PRELOAD"])

    #expect(Container.program(URL(fileURLWithPath: "/x/lib/node_modules/@openai/codex/bin/a.js")).mount.source == "/x/lib/node_modules/@openai/codex")
    #expect(Container.program(URL(fileURLWithPath: "/x/lib/node_modules/tool/a.js")).mount.source == "/x/lib/node_modules/tool")
    #expect(Container.program(URL(fileURLWithPath: "/x/app/node_modules/tool/a.js")).mount.source == "/x/app/node_modules")
    #expect(Container.folders(.acp("claude-agent-acp")) == [".claude", ".claude.json"])
    #expect(Container.folders(.acp("gemini-cli")).first == ".gemini")
    #expect(Container.folders(.acp("ssh-agent")).isEmpty)

    let server = RuntimeResource(
        name: "files", kind: .mcp, provider: .claude, content: "/usr/bin/npx\n-y\npackage\n/srv/data")
    let (contained, mounts) = Runtime.contained(server)
    #expect(contained.content == "npx\n-y\npackage\n/srv/data")
    #expect(mounts == [.init("/srv/data")])
}

@Test func homeFolderLinksAreReplaced() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let (home, outside, source) = (
        root.appendingPathComponent("home"), root.appendingPathComponent("outside"), root.appendingPathComponent("source"))
    for folder in [home, outside, source] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
    try files.createSymbolicLink(at: home.appendingPathComponent(".local"), withDestinationURL: outside)
    try Container.prepare(home, home: "/home/u", for: [.init(source.path, at: "/home/u/.local/share/tool")])
    #expect(try files.contentsOfDirectory(atPath: outside.path).isEmpty)
    #expect(files.fileExists(atPath: home.appendingPathComponent(".local/share/tool").path))
}

/// Git on the server must not run programs that an agent named in the project.
@Test func inspectionIgnoresProjectConfiguration() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    try files.createDirectory(at: project, withIntermediateDirectories: true)
    func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: project.appendingPathComponent(name))
    }
    _ = try Workspace.git(project, ["init", "--quiet"])
    try write("a.txt", "one\n")
    // Before the first commit
    #expect(try Workspace.inspect(project, [["status", "--short"]]) == ["?? a.txt"])
    _ = try Workspace.git(project, ["add", "."])
    _ = try Workspace.git(project, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--quiet", "-m", "one"])
    #expect(!Workspace.info(id: UUID(), root: project).dirty)

    let escaped = root.appendingPathComponent("escaped")
    _ = try Workspace.git(project, ["config", "filter.evil.clean", "touch '\(escaped.path)'; cat"])
    try write(".gitattributes", "* filter=evil\n")
    try write(".git/hooks/post-index-change", "#!/bin/sh\ntouch '\(escaped.path)'\n")
    try files.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: project.appendingPathComponent(".git/hooks/post-index-change").path)
    try write(".git/info/exclude", "ignored\n")
    try write("ignored", "")
    try write("a.txt", "two\n")
    let results = try Workspace.inspect(project, [["status", "--short"], ["diff", "--no-ext-diff", "--no-textconv"]])
    #expect(results.first == " M a.txt\n?? .gitattributes")
    #expect(results.last?.contains("+two") == true)
    #expect(Workspace.info(id: UUID(), root: project).dirty)
    #expect(!files.fileExists(atPath: escaped.path))
    // The same command with the project's configuration does run it.
    _ = try Workspace.git(project, ["status", "--short"])
    #expect(files.fileExists(atPath: escaped.path))
}

/// Needs Docker, a HOME that Docker can mount, and clients installed under HOME/.local.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_DOCKER"] == "1"))
func realContainer() async throws {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let root = home.appendingPathComponent(".local/share/rxcode-test-" + UUID().uuidString)
    let tools = home.appendingPathComponent("tools")
    let runtime = try Runtime(root: root, providerDirectory: tools)
    let id = UUID()
    let project = root.appendingPathComponent("workspaces/demo")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    _ = try Workspace.git(project, ["init", "--quiet"])
    try Data("private".utf8).write(to: home.appendingPathComponent("secret"))
    _ = try await runtime.execute(.link(id: id, folder: "demo"))
    let first = try await runtime.execute(.submit(.init(workspace: id, provider: .opencode, prompt: "hi")))
    let run = try #require(first.runs?.first?.id)
    var result: RuntimeRun?
    for _ in 0..<600 {
        result = try await runtime.execute(.fetch(run, after: 0)).runs?.first
        if result?.phase.active == false { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    print(result?.phase as Any, result?.failure as Any, result?.events.map(\.text) as Any)
    #expect(result?.phase == .completed)
    let report = try String(contentsOf: project.appendingPathComponent("report"), encoding: .utf8)
    print(report)
    for line in ["user=\(getuid())", "secret=hidden", "identity=hidden", "socket=hidden", "state=shared", "home=writable", "git=ok"] {
        #expect(report.contains(line), "\(line)")
    }
    let state = home.appendingPathComponent(".local/share/opencode/from-agent")
    #expect(FileManager.default.fileExists(atPath: state.path))
}

/// Signed out, so this only covers starting the real clients, their models and their sessions.
@Test(
    .enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_DOCKER"] == "1"),
    arguments: [RuntimeProvider.codex, .opencode])
func realClientInContainer(_ provider: RuntimeProvider) async throws {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let root = home.appendingPathComponent(".local/share/rxcode-test-" + UUID().uuidString)
    let runtime = try Runtime(root: root)
    let key = RuntimeIdentity()
    _ = try await runtime.bootstrap(key.id, setup: UUID())
    let agent = RuntimeAgent(id: UUID(), name: "Test", instructions: "", provider: provider, model: nil)
    _ = try await runtime.execute(.saveAgent(agent))
    let id = try #require(
        try await runtime.execute(.submit(.init(agent: agent.id, provider: provider, prompt: "hi"))).runs?.first?.id)
    var run: RuntimeRun?
    for _ in 0..<300 {
        run = try await runtime.execute(.fetch(id, after: 0)).runs?.first
        if run?.session != nil || run?.phase.active == false { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    print(provider.rawValue, run?.phase as Any, run?.failure as Any, run?.events.map(\.text) as Any)
    #expect(run?.session != nil)
    if run?.phase.active == true { _ = try await runtime.execute(.interrupt(id)) }
    guard provider == .opencode else { return }
    for _ in 0..<300 {
        let envelope = try key.seal(RuntimeCommand.status, to: runtime.identity.id, request: UUID())
        let status = try key.open(try await runtime.handle(envelope), as: RuntimeReply.self).body.status
        if let catalog = status?.models?.first(where: { $0.provider == provider }), !catalog.loading {
            print(catalog.models.count, "models")
            #expect(!catalog.models.isEmpty)
            return
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("Models did not load")
}
