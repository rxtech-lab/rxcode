import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

struct Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let runtime: Runtime
    /// Most tests run their scripted clients directly, so they don't need Docker.
    init(isolated: Bool = false) throws {
        // As in the rxcode command. A client can exit while the runtime writes to it.
        signal(SIGPIPE, SIG_IGN)
        if !isolated {
            var state = Runtime.State()
            state.isolated = false
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: root.appendingPathComponent("config.json"))
        }
        runtime = try Runtime(root: root, providerDirectory: root)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func send(_ command: RuntimeCommand, from key: RuntimeIdentity, at time: Date = .now) async throws
        -> RuntimeReply
    {
        let id = UUID()
        let encrypted = try key.seal(command, to: runtime.identity.id, request: id, now: time)
        let result = try await runtime.handle(encrypted, now: time)
        let packet = try key.open(result, as: RuntimeReply.self, now: time)
        #expect(packet.id == id)
        return packet.body
    }
    func wait(_ id: UUID, for phase: RuntimeRun.Phase) async throws -> RuntimeRun {
        for _ in 0..<200 {
            if let run = try await runtime.execute(.fetch(id, after: 0)).runs?.first, run.phase == phase {
                return run
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw RuntimeFailure("Run did not reach \(phase)")
    }
}

@Test func invitationAndRevocation() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let key = RuntimeIdentity()
    let other = RuntimeIdentity()
    let invitation = try await f.runtime.invite(
        direct: URL(string: "http://localhost:8321/runtime"), relay: nil)
    let token = try RuntimeInvitation.parse(invitation.link())
    let join = RuntimeCommand.join(invitation: token.id, proof: token.proof(for: key.id))
    #expect(try await f.send(join, from: other).error != nil)
    #expect(try await f.send(join, from: key, at: token.expires).error != nil)
    #expect(try await f.send(join, from: key).code == token.confirmation(for: key.id))
    #expect(try await f.send(.status, from: key).status == nil)
    try await f.runtime.confirm(
        token.id, code: token.confirmation(for: key.id), permissions: [.status])
    #expect(try await f.send(join, from: key).error != nil)
    #expect(try await f.send(.status, from: key).status != nil)
    #expect(try await f.send(.runs, from: key).error != nil)
    let second = try Runtime(root: f.root)
    #expect(second.identity.id == token.runtime)
    #expect(try await second.execute(.devices).devices?[key.id] == [.status])
    _ = try await f.runtime.execute(.revoke(key.id))
    #expect(try await f.send(.status, from: key).error != nil)
}

@Test func pairedDeviceInvites() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let mac = RuntimeIdentity()
    let viewer = RuntimeIdentity()
    let phone = RuntimeIdentity()
    let stranger = RuntimeIdentity()
    let relay = URL(string: "wss://relay.example/ws")
    _ = try await f.runtime.bootstrap(mac.id, setup: UUID())
    _ = try await f.runtime.bootstrap(viewer.id, setup: UUID())
    _ = try await f.runtime.execute(.grant(viewer.id, RuntimePermission.invited))
    #expect(try await f.send(.status, from: mac).status?.invites == true)
    let open = RuntimeCommand.invite(.open(direct: nil, relay: relay))

    // Only a device that manages access can invite, and only to a usable address.
    #expect(try await f.send(open, from: viewer).error != nil)
    #expect(try await f.send(open, from: stranger).error != nil)
    #expect(try await f.send(.invite(.open(direct: nil, relay: nil)), from: mac).error != nil)
    let insecure = URL(string: "ws://relay.example/ws")
    #expect(try await f.send(.invite(.open(direct: nil, relay: insecure)), from: mac).error != nil)

    // Refreshing the code replaces the device's own invitation.
    let first = try #require(try await f.send(open, from: mac).invitation)
    let token = try RuntimeInvitation.parse(
        #require(try await f.send(open, from: mac).invitation).link())
    #expect(token.runtime == f.runtime.identity.id)
    #expect(token.relay == relay)
    #expect(try await f.send(.invite(.poll(first.id)), from: mac).error != nil)
    #expect(
        try await f.send(.join(invitation: first.id, proof: first.proof(for: phone.id)), from: phone).error
            != nil)

    let waiting = try await f.send(.invite(.poll(token.id)), from: mac)
    #expect(waiting.error == nil && waiting.code == nil)
    let code = try #require(
        try await f.send(.join(invitation: token.id, proof: token.proof(for: phone.id)), from: phone).code)
    #expect(try await f.send(.invite(.poll(token.id)), from: mac).code == code)
    #expect(try await f.send(.status, from: phone).status == nil)
    #expect(try await f.send(.invite(.confirm(token.id, code: "wrong")), from: mac).error != nil)
    #expect(try await f.send(.invite(.confirm(token.id, code: code)), from: phone).error != nil)

    // Another administrator can neither approve nor cancel it.
    _ = try await f.runtime.execute(.grant(viewer.id, Set(RuntimePermission.allCases)))
    #expect(try await f.send(open, from: viewer).error != nil)
    #expect(try await f.send(.invite(.confirm(token.id, code: code)), from: viewer).error != nil)
    _ = try await f.send(.invite(.cancel(token.id)), from: viewer)

    #expect(try await f.send(.invite(.confirm(token.id, code: code)), from: mac).error == nil)
    #expect(try await f.send(.invite(.confirm(token.id, code: code)), from: mac).error == nil)
    #expect(try await f.send(.status, from: phone).status?.permissions == RuntimePermission.invited)

    // Closing the sheet frees the runtime for an invitation from the terminal.
    let last = try #require(try await f.send(open, from: mac).invitation)
    await #expect(throws: RuntimeFailure.self) { _ = try await f.runtime.invite(direct: nil, relay: relay) }
    _ = try await f.send(.invite(.cancel(last.id)), from: mac)
    let terminal = try await f.runtime.invite(direct: nil, relay: relay)
    #expect(try await f.send(open, from: mac).error != nil)
    #expect(try await f.send(.invite(.poll(terminal.id)), from: mac).error != nil)
}

@Test func workspaceIsolation() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let id = UUID()
    let dir = f.root.appendingPathComponent("workspaces/example")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: dir.appendingPathComponent("external"), withDestinationURL: f.root)
    _ = try await f.runtime.execute(.link(id: id, folder: "example"))
    let first = try await f.runtime.execute(
        .save(id, path: "test", data: Data("one".utf8), revision: nil))
    _ = try await f.runtime.execute(
        .save(id, path: "test", data: Data("two".utf8), revision: first.revision))
    await #expect(throws: RuntimeFailure.self) {
        try await f.runtime.execute(.save(id, path: "test", data: Data(), revision: first.revision))
    }
    let revision = try #require(first.revision)
    await #expect(throws: RuntimeFailure.self) {
        try await f.runtime.execute(.delete(id, path: "test", revision: revision))
    }
    let current = Data("two".utf8).runtimeDigest
    for name in ["../outside", "external", ".git", "test"] {
        await #expect(throws: RuntimeFailure.self) {
            try await f.runtime.execute(.rename(id, path: "test", name: name, revision: current))
        }
    }
    _ = try await f.runtime.execute(.rename(id, path: "test", name: "next", revision: current))
    #expect(try await f.runtime.execute(.read(id, path: "next")).revision == current)
    _ = try await f.runtime.execute(.delete(id, path: "next", revision: current))
    #expect(try await f.runtime.execute(.list(id, path: "")).files == [])
    for path in ["external/identity", "../identity", "/etc/passwd", "a/../test", ""] {
        await #expect(throws: RuntimeFailure.self) {
            try await f.runtime.execute(.read(id, path: path))
        }
    }
}

@Test func personalAgentAndHandoff() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let script = f.root.appendingPathComponent("opencode")
    try """
    #!/bin/sh
    read -r init
    echo '{"id":1,"result":{}}'
    read -r new
    echo '{"id":2,"result":{"sessionId":"agent-session"}}'
    read -r prompt
    case "$prompt" in *standing*) ;; *) exit 2 ;; esac
    echo '{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Working"}}}}'
    echo '{"method":"session/request_permission","id":22,"params":{"toolCall":{"title":"Edit file"},"options":[{"kind":"allow_once","optionId":"once"}]}}'
    read -r reply
    case "$reply" in *once*) echo approved > result ;; *) exit 3 ;; esac
    echo '{"id":4,"result":{"stopReason":"end_turn"}}'
    """.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let agent = RuntimeAgent(
        id: UUID(), name: "Sam", instructions: "standing instructions", provider: .opencode, model: nil)
    let mac = RuntimeIdentity()
    let phone = RuntimeIdentity()
    for device in [mac, phone] { _ = try await f.runtime.bootstrap(device.id, setup: UUID()) }
    _ = try await f.send(.saveAgent(agent), from: mac)
    let submission = RuntimeSubmission(agent: agent.id, provider: .opencode, prompt: "hello")
    let packet = try mac.seal(RuntimeCommand.submit(submission), to: f.runtime.identity.id, request: UUID())
    let firstReply = try await f.runtime.handle(packet)
    let response = try mac.open(firstReply, as: RuntimeReply.self).body
    let retried = try await f.runtime.handle(packet)
    #expect(try mac.open(retried, as: RuntimeReply.self).body.runs?.first?.id == response.runs?.first?.id)
    let id = try #require(response.runs?.first?.id)
    let run = try await f.wait(id, for: .waiting)
    #expect(run.events.first?.text == "Working")
    #expect(try await f.send(.submit(submission), from: mac).runs?.first?.id == id)
    let approval = try #require(run.pending)
    let decision = RuntimeCommand.decide(id, approval: approval.id, allow: true)
    async let one = f.send(decision, from: phone)
    async let two = f.send(decision, from: mac)
    let replies = try await [one, two]
    #expect(replies.filter { $0.error == nil }.count == 1)
    _ = try await f.wait(id, for: .completed)
    let second = try Runtime(root: f.root)
    let saved = try await second.execute(.fetch(id, after: 1)).runs?.first
    #expect(saved?.session == "agent-session")
    #expect(saved?.events.first?.id == 2)
    #expect(saved?.phase == .completed)
    #expect(try await second.execute(.agents).agents == [agent])
    #expect(
        try String(
            contentsOf: f.root.appendingPathComponent("agents/\(agent.id.uuidString)/result"),
            encoding: .utf8) == "approved\n")
    let follow = RuntimeSubmission(agent: agent.id, parent: id, provider: .opencode, prompt: "again")
    let continuation = try await f.send(.submit(follow), from: phone)
    let child = try #require(continuation.runs?.first?.id)
    let waiting = try await f.wait(child, for: .waiting)
    let request = try #require(waiting.pending)
    _ = try await f.send(.revoke(phone.id), from: mac)
    let stale = try await f.send(.decide(child, approval: request.id, allow: true), from: phone)
    #expect(stale.error != nil)
    #expect(try await f.runtime.execute(.fetch(child, after: 0)).runs?.first?.pending?.id == request.id)
    let recovered = try Runtime(root: f.root)
    #expect(try await recovered.execute(.fetch(child, after: 0)).runs?.first?.phase == .interrupted)
    _ = try await f.send(.interrupt(child), from: mac)
    _ = try await f.wait(child, for: .interrupted)
}

@Test func interruptStopsProcessGroup() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let script = f.root.appendingPathComponent("opencode")
    try """
    #!/bin/sh
    read -r init
    echo '{"id":1,"result":{}}'
    read -r new
    echo '{"id":2,"result":{"sessionId":"interrupt-test"}}'
    read -r prompt
    (sleep 1 && echo escaped > orphan) &
    echo '{"method":"session/request_permission","id":42,"params":{"toolCall":{"title":"Wait"},"options":[{"kind":"allow_once","optionId":"once"}]}}'
    read -r reply
    """.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let profile = RuntimeAgent(id: UUID(), name: "Test", instructions: "", provider: .opencode, model: nil)
    _ = try await f.runtime.execute(.saveAgent(profile))
    let start = try await f.runtime.execute(.submit(.init(agent: profile.id, provider: .opencode, prompt: "Wait")))
    let run = try #require(start.runs?.first)
    _ = try await f.wait(run.id, for: .waiting)
    _ = try await f.runtime.execute(.interrupt(run.id))
    let result = try await f.wait(run.id, for: .interrupted)
    #expect(result.pending == nil)
    try await Task.sleep(for: .milliseconds(1400))
    let orphan = f.root.appendingPathComponent("agents/\(profile.id.uuidString)/orphan")
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
}

/// Test-only disposable identities cross the container boundary. Both sides
/// must decode the other platform's authenticated packet, including its body.
@Test(.enabled(if: ProcessInfo.processInfo.environment["INTEROP"] != nil))
func interop() async throws {
    guard let mode = ProcessInfo.processInfo.environment["INTEROP"] else { return }
    let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["EXCHANGE"] ?? "/work")
    func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
    let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    if mode == "prepare" {
        let a = RuntimeIdentity()
        let b = RuntimeIdentity()
        try a.privateBytes.write(to: file("client"))
        try b.privateBytes.write(to: file("server"))
        let request = try a.seal(RuntimeCommand.status, to: b.id, request: UUID(), now: epoch)
        try JSONEncoder().encode(request).write(to: file("request"))
    } else if mode == "respond" {
        let b = try RuntimeIdentity(privateBytes: Data(contentsOf: file("server")))
        let envelope = try JSONDecoder().decode(
            RuntimeEnvelope.self, from: Data(contentsOf: file("request")))
        let request = try b.open(envelope, as: RuntimeCommand.self, now: epoch)
        guard case .status = request.body else { throw RuntimeFailure("Wrong command") }
        var reply = RuntimeReply()
        reply.code = "Linux"
        try JSONEncoder().encode(b.seal(reply, to: envelope.from, request: request.id, now: epoch))
            .write(to: file("reply"))
    } else {
        let a = try RuntimeIdentity(privateBytes: Data(contentsOf: file("client")))
        let reply = try JSONDecoder().decode(
            RuntimeEnvelope.self, from: Data(contentsOf: file("reply")))
        #expect(try a.open(reply, as: RuntimeReply.self, now: epoch).body.code == "Linux")
    }
}
