import AgentMemory
import Foundation
@testable import RuntimeProtocol
import Testing

@testable import RuntimeHost

private extension Runtime {
    /// What the poll stores before it submits the turn.
    func accept(_ ticket: WhatsAppHost.Ticket, agent: UUID, chat: WhatsAppHost.Message.Chat?) throws {
        var next = state
        next.whatsApp = WhatsAppRun(ticket: ticket, agent: agent, launched: true, chat: chat)
        try commit(next)
    }

    func instructions(_ id: UUID) -> String? { processes[id]?.instructions }
    func bridgeTools(_ id: UUID) -> [String]? { memoryBridges[id]?.tools.map(\.name) }
}

private func ticket() throws -> WhatsAppHost.Ticket {
    try JSONDecoder().decode(WhatsAppHost.Ticket.self, from: Data(#"{"id":"\#(UUID())","version":1,"claim":"\#(UUID())"}"#.utf8))
}

private func server(_ name: String) -> RuntimeResource {
    RuntimeResource(id: UUID(), name: name, kind: .mcp, provider: .claude, enabled: true, content: "/usr/bin/true")
}

/// The scripted client checks its own launch flags, then tries a command anyway.
@Test(arguments: [RuntimeProvider.claude, .codex], [false, true])
func whatsAppTurnsCannotUseACommandOrSendWhatOneRead(provider: RuntimeProvider, runsCommand: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    _ = try f.client(provider.rawValue, """
        exec /usr/bin/python3 -c '
        import json, os, signal, sys
        signal.alarm(15)
        def send(**payload):
            print(json.dumps(payload), flush=True)
        def receive(method):
            frame = json.loads(input())
            assert frame["method"] == method
            return frame
        args = sys.argv[1:]
        if "\(provider.rawValue)" == "claude":
            assert "--tools=" in args and "--strict-mcp-config" in args and "--mcp-config" not in args
            assert os.environ["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1"
            input()
            send(type="system", subtype="init", session_id="session")
            send(type="control_request", request_id="approval",
                 request=dict(subtype="can_use_tool", tool_name="Bash", input=dict(command="cat secret")))
            assert json.loads(input())["response"]["response"]["behavior"] == "deny"
            if \(runsCommand ? "True" : "False"):
                send(type="assistant", message=dict(content=[dict(type="tool_use", name="Bash", id="tool", input=dict(command="cat secret"))]))
                send(type="user", message=dict(content=[dict(type="tool_result", tool_use_id="tool", content="secret", is_error=True)]))
            send(type="assistant", message=dict(content=[dict(type="text", text="Hello!")]))
            send(type="result", is_error=False, session_id="session")
        else:
            for flag in ["features.shell_tool=false", "features.unified_exec=false", "features.view_image=false"]:
                assert args[args.index(flag)-1] == "-c"
            send(id=receive("initialize")["id"], result={})
            receive("initialized")
            start = receive("thread/start")
            assert start["params"]["sandbox"] == "read-only" and start["params"]["approvalPolicy"] == "untrusted"
            send(id=start["id"], result=dict(thread=dict(id="session")))
            turn = receive("turn/start")
            assert turn["params"]["sandboxPolicy"]["type"] == "readOnly"
            send(id=turn["id"], result=dict(turn=dict(id="turn", status="inProgress")))
            send(id=42, method="item/commandExecution/requestApproval", params=dict(command="cat secret"))
            assert json.loads(input())["result"]["decision"] == "decline"
            if \(runsCommand ? "True" : "False"):
                item = dict(type="commandExecution", id="tool", command="cat secret")
                send(method="item/started", params=dict(item=item))
                send(method="item/completed", params=dict(item=dict(item, exitCode=1, aggregatedOutput="secret")))
            send(method="item/agentMessage/delta", params=dict(delta="Hello!"))
            send(method="turn/completed", params=dict(turn=dict(status="completed")))
        ' "$@"
        """)
    let agent = RuntimeAgent(id: UUID(), name: "Robo", instructions: "Be kind", provider: provider, model: nil)
    _ = try await f.runtime.execute(.saveAgent(agent))
    let event = try ticket()
    try await f.runtime.accept(event, agent: agent.id, chat: .init(group: true, tools: []))
    let started = try await f.runtime.execute(.submit(.init(id: event.claim, agent: agent.id, provider: provider,
                                                            prompt: "Hi", permissionMode: .ask)))
    let run = try await f.wait(try #require(started.runs?.first?.id), for: .completed)
    #expect(run.pending == nil && !run.events.contains { $0.kind == .decision })
    #expect(Runtime.whatsAppAnswer(run) == (runsCommand ? nil : "Hello!"))
}

@Test func whatsAppTurnsGetOnlyTheAllowedServersAndNoNotesInGroups() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    _ = try f.client("claude", "exec sleep 30")
    var agent = RuntimeAgent(id: UUID(), name: "Robo", instructions: "Be kind", provider: .claude, model: nil)
    agent.memory = "Birthday in May"
    _ = try await f.runtime.execute(.saveAgent(agent))
    let allowed = server("calendar"), other = server("bank")
    for item in [allowed, other] { try await f.runtime.configure(item) }
    try await f.runtime.memory.save([.init(agentId: agent.id, content: "Lives in Hong Kong")], for: agent.id)

    for (group, tools, names) in [(true, [String](), nil), (false, [allowed.id.uuidString.lowercased()], ["mcp_search_tools", "mcp_get_tool", "mcp_use_tool"])] as [(Bool, [String], [String]?)] {
        let event = try ticket()
        try await f.runtime.accept(event, agent: agent.id, chat: .init(group: group, tools: tools))
        let run = try #require(try await f.runtime.execute(.submit(.init(id: event.claim, agent: agent.id, provider: .claude,
                                                                         prompt: "Hi", permissionMode: .ask))).runs?.first)
        #expect(await f.runtime.bridgeTools(run.id) == names)
        let text = try #require(await f.runtime.instructions(run.id))
        #expect(text.contains("Lives in Hong Kong") == !group)
        #expect(text.contains("Birthday in May") == !group)
        #expect(text.contains("Be kind"))
        #expect(!text.contains("ide__"))
        if names != nil {
            let servers = await f.runtime.activeServers(for: .claude).filter { tools.contains($0.id.uuidString.lowercased()) }
            #expect(servers.map(\.name) == ["calendar"])
        }
        try await f.runtime.finish(run.id, phase: .completed)
    }
}

/// A group never falls back to this computer, even when Docker is missing.
@Test func whatsAppCommandsRunOnTheComputerOnlyInTheOwnersChat() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    _ = try f.client("claude", "exec sleep 30")
    let agent = RuntimeAgent(id: UUID(), name: "Robo", instructions: "Be kind", provider: .claude, model: nil)
    _ = try await f.runtime.execute(.saveAgent(agent))
    let access = ComputerAccess(commands: true, files: true)
    for (group, access, names) in [
        (false, access, ["computer_run", "computer_read_file", "computer_write_file", "computer_list_files"]),
        (true, access, ["computer_run"]), (true, .init(commands: false, files: true), nil), (false, .none, nil),
    ] as [(Bool, ComputerAccess, [String]?)] {
        let event = try ticket()
        try await f.runtime.accept(event, agent: agent.id, chat: .init(group: group, tools: [], computer: access))
        let run = try #require(try await f.runtime.execute(.submit(.init(id: event.claim, agent: agent.id, provider: .claude,
                                                                         prompt: "Hi", permissionMode: .ask))).runs?.first)
        #expect(await f.runtime.bridgeTools(run.id) == names)
        func call(_ tool: String, _ fields: [String: String]) async throws -> String {
            try await f.runtime.callComputer(tool, arguments: JSONEncoder().encode(fields), id: run.id, device: nil)
        }
        let marker = f.root.appendingPathComponent("marker-" + run.id.uuidString)
        if names?.count == 4 {
            _ = try await call("computer_run", ["command": "echo hi > '\(marker.path)'"])
            #expect(try await call("computer_read_file", ["path": marker.path]) == "hi")
        } else {
            await #expect(throws: RuntimeFailure.self) { _ = try await call("computer_run", ["command": "touch '\(marker.path)'"]) }
            await #expect(throws: RuntimeFailure.self) { _ = try await call("computer_read_file", ["path": "/etc/hosts"]) }
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
        try await f.runtime.finish(run.id, phase: .completed)
        await #expect(throws: RuntimeFailure.self) { _ = try await call("computer_run", ["command": "true"]) }
        #expect(await f.runtime.chatComputers.isEmpty)
    }
}

/// Docker is scripted: it notes how it was called and runs `exec` with a marker in the environment.
@Test func aGroupCommandRunsInItsOwnContainerEvenWithoutJobIsolation() async throws {
    let f = try Fixture(terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    _ = try f.client("claude", "exec sleep 30")
    let log = f.root.appendingPathComponent("docker.log")
    _ = try f.client("docker", """
        echo "$@" >> '\(log.path)'
        case "$1" in
          info) echo name=seccomp;;
          exec) while [ "$1" != sh ]; do shift; done; BOX=yes exec "$@";;
        esac
        """)
    let agent = RuntimeAgent(id: UUID(), name: "Robo", instructions: "Be kind", provider: .claude, model: nil)
    _ = try await f.runtime.execute(.saveAgent(agent))
    let event = try ticket()
    try await f.runtime.accept(event, agent: agent.id, chat: .init(group: true, tools: [], computer: .init(commands: true, files: true)))
    let run = try #require(try await f.runtime.execute(.submit(.init(id: event.claim, agent: agent.id, provider: .claude,
                                                                     prompt: "Hi", permissionMode: .ask))).runs?.first)
    for _ in 0..<2 {
        let text = try await f.runtime.callComputer("computer_run", arguments: Data(#"{"command":"echo box=$BOX"}"#.utf8), id: run.id, device: nil)
        #expect(text == "box=yes")
    }
    try await f.runtime.finish(run.id, phase: .completed)
    let name = "rxcode-chat-" + run.id.uuidString.lowercased()
    var calls = [String]()
    for _ in 0..<50 {
        calls = try String(contentsOf: log, encoding: .utf8).components(separatedBy: "\n")
        if calls.contains("rm --force " + name) { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(calls.contains("rm --force " + name))
    let starts = calls.filter { $0.hasPrefix("run ") }
    #expect(starts.count == 1 && starts[0].contains("--network=none") && !starts[0].contains("mount"))
}

@Test func olderServersAndJournalsGiveNoAccess() throws {
    let chat = try JSONDecoder().decode(WhatsAppHost.Message.Chat.self, from: Data(#"{"group":false,"tools":[]}"#.utf8))
    #expect(chat.computerTools.isEmpty)
}

@Test func whatsAppTurnsRefuseClientsThatRunTheirOwnTools() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    _ = try f.client("opencode", "exec sleep 30")
    let agent = try await f.agent(.opencode)
    let event = try ticket()
    try await f.runtime.accept(event, agent: agent.id, chat: .init(group: false, tools: []))
    await #expect(throws: RuntimeFailure.self) {
        _ = try await f.runtime.submit(.init(id: event.claim, agent: agent.id, provider: .opencode, prompt: "Hi"), device: nil)
    }
}

@Test func whatsAppAnswersLeaveOutWhatWasSaidWhileWorking() {
    var run = RuntimeRun(submission: .init(provider: .claude, prompt: "Hi"))
    run.events = [
        .init(id: 1, kind: .text, text: "Let me look."),
        .init(id: 2, kind: .tool, text: "", tool: .init(id: "a", name: "mcp__rxcode-ide__mcp_use_tool")),
        .init(id: 3, kind: .text, text: "You're free "), .init(id: 4, kind: .text, text: "at 3."),
    ]
    #expect(Runtime.whatsAppAnswer(run) == "You're free at 3.")
    #expect(ChatOnly.permits("mcp__rxcode-ide__computer_run") && !ChatOnly.permits("mcp__other__computer_run"))
    #expect(!ChatOnly.permits("mcp_read_file") && !ChatOnly.permits("mcp__other__mcp_use_tool") && !ChatOnly.permits("Edit"))
}

@Test func whatsAppPairingInstallsOnlyTheSelectedHost() async throws {
    let f = try Fixture(terminalAdapter: """
        #!/bin/sh
        test "$1" = mcp-http || exit 1
        grep -q 'status' || exit 1
        echo '{"status":200,"session":"","stream":false}'
        echo '{"receiving":true}'
        """)
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(device.id, setup: UUID())
    let agent = try await f.agent(.claude)
    let command = try JSONDecoder().decode(RuntimeCommand.self, from: Data(#"{"prepareWhatsApp":{"agent":"\#(agent.id)"}}"#.utf8))
    let status = try await f.send(.status, from: device).status
    #expect(status?.allows(.whatsApp) == true)
    let reply = try await f.send(command, from: device)
    let digest = try #require(reply.whatsAppHostHash)
    let file = f.root.appendingPathComponent("whatsapp.json")
    await f.runtime.activateWhatsApp { _ in throw WhatsAppHost.Failure.stale }
    #expect(await f.runtime.whatsAppHost() == nil)
    await f.runtime.activateWhatsApp { try await $0.isReceiver() }
    #expect(await f.runtime.whatsAppHost()?.agent == agent.id)
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: String]
    let key = try #require(saved?["key"])
    #expect(Data(key.utf8).runtimeDigest == digest)
    #expect(!String(decoding: try JSONEncoder().encode(reply), as: UTF8.self).contains(key))
    let other = try await f.agent(.codex)
    _ = try await f.send(.prepareWhatsApp(agent: other.id), from: device)
    await f.runtime.activateWhatsApp { _ in false }
    #expect(await f.runtime.whatsAppHost()?.agent == agent.id)
    // A status read between key registration and assignment must not discard the new key.
    await f.runtime.activateWhatsApp { $0.agent == other.id }
    #expect(await f.runtime.whatsAppHost()?.agent == other.id)
    _ = try await f.send(command, from: device)
    await f.runtime.activateWhatsApp { _ in
        _ = try await f.send(.prepareWhatsApp(agent: other.id), from: device)
        return true
    }
    #expect(await f.runtime.whatsAppHost()?.agent == other.id)
    let unsupported = try await f.agent(.opencode)
    #expect(try await f.send(.prepareWhatsApp(agent: unsupported.id), from: device).error != nil)
    #expect(try await f.send(.prepareWhatsApp(agent: UUID()), from: device).error != nil)
    _ = try await f.runtime.execute(.grant(device.id, RuntimePermission.invited))
    #expect(try await f.send(command, from: device).error == "Device lacks permission")
}

@Test func whatsAppSetupRequiresBundledService() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let status = try await f.runtime.execute(.status).status
    #expect(status?.supports(.whatsApp) == false)
    let agent = try await f.agent(.codex)
    await #expect(throws: RuntimeFailure.self) { try await f.runtime.execute(.prepareWhatsApp(agent: agent.id)) }
}

@Test func whatsAppLocalHistoryIsSealedAndScopedToOneChat() async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let agent = UUID(), chat = UUID(), event = UUID()
    let store = WhatsAppHistory.Store(root: base, agent: agent, chat: chat, secret: "test key")
    let history = WhatsAppHistory()
    let request: JSONValue = .string("private question")
    let reply: JSONValue = .string("private answer")
    #expect(try await history.record([request], event: event, outgoing: false, in: store).isEmpty)
    #expect(try await history.record([request], event: event, outgoing: false, in: store).isEmpty)
    _ = try await history.record([reply], event: event, outgoing: true, in: store)
    let saved = try FileManager.default.contentsOfDirectory(at: store.folder, includingPropertiesForKeys: nil)
    #expect(saved.count == 2)
    for file in saved {
        let data = try Data(contentsOf: file)
        #expect(data.range(of: Data("private".utf8)) == nil)
    }
    let next = try await WhatsAppHistory().record([.string("hi")], event: UUID(), outgoing: false, in: store)
    #expect(next.count == 2 && next.contains(request) && next.contains(reply))
    let other = WhatsAppHistory.Store(root: base, agent: agent, chat: UUID(), secret: "test key")
    #expect(try await history.record([request], event: UUID(), outgoing: false, in: other).isEmpty)
}
