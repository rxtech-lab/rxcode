import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

/// Stands in for the Go adapter.
private let adapter = """
    #!/usr/bin/env python3
    import socket, sys, threading
    if sys.argv[1] == 'terminal':
        s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[2])
        def up():
            for line in sys.stdin.buffer: s.sendall(line)
            s.shutdown(socket.SHUT_WR)
        threading.Thread(target=up, daemon=True).start()
        for line in s.makefile('rb'): sys.stdout.buffer.write(line); sys.stdout.buffer.flush()
    """

/// Claude, which opens a terminal, asks for a password and reports the last screen.
private let client = """
    #!/usr/bin/env python3
    import json, subprocess, sys
    sys.stdin.readline()
    def emit(**x): print(json.dumps(x), flush=True)
    emit(type='system', subtype='init', session_id='session')
    config = json.loads(sys.argv[sys.argv.index('--mcp-config') + 1])['mcpServers']['rxcode-terminal']
    p = subprocess.Popen([config['command']] + config['args'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    count = 0
    def rpc(method, params):
        global count
        count += 1
        p.stdin.write(json.dumps(dict(jsonrpc='2.0', id=count, method=method, params=params)) + '\\n'); p.stdin.flush()
        return json.loads(p.stdout.readline())['result']
    def tool(name, **arguments):
        result = rpc('tools/call', dict(name=name, arguments=arguments))
        text = result['content'][0]['text']
        if result['isError']: raise SystemExit(text)
        head, screen = text.split('\\nscreen:\\n', 1)
        return dict([line.split(': ', 1) for line in head.split('\\n')], screen=screen)
    assert rpc('initialize', dict(protocolVersion='2025-06-18'))['protocolVersion'] == '2025-06-18'
    assert len(rpc('tools/list', {})['tools']) == 5
    t = tool('terminal_open', title='Unlock', command="read -rsp 'Password: ' p; echo; echo \\"length ${#p} $p\\"; sleep 20")
    r = tool('terminal_ask', terminal_id=t['terminal_id'], kind='input', message='Unlock the server')
    text = r['user'] + ' ' + r['screen']
    emit(type='assistant', message=dict(id='m', role='assistant', content=[dict(type='text', text=text)]), session_id='session')
    emit(type='result', is_error=False, session_id='session')
    """

private func submit(_ fixture: Fixture, mode: RuntimePermissionMode? = nil) async throws -> RuntimeRun {
    let file = fixture.root.appendingPathComponent("claude")
    try Data(client.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    return try #require(
        try await fixture.runtime.execute(
            .submit(.init(agent: agent.id, provider: .claude, prompt: "Unlock", permissionMode: mode))
        ).runs?.first)
}

private func request(_ fixture: Fixture, _ run: RuntimeRun, from key: RuntimeIdentity) async throws -> RuntimeTerminal {
    for _ in 0..<200 {
        let reply = try await fixture.send(.terminal(.list(conversation: run.conversationID!.uuidString)), from: key)
        if let error = reply.error { throw RuntimeFailure(error) }
        if let terminal = reply.terminal?.terminals.first(where: { $0.request != nil }) { return terminal }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw RuntimeFailure("The agent did not ask")
}

@Test(arguments: [false, true]) func phoneAnswersAnAgentsTerminal(isolated: Bool) async throws {
    let fixture = try Fixture(isolated: isolated, terminalAdapter: adapter)
    defer { fixture.cleanup() }
    if isolated { try fixture.docker() }
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    _ = try await fixture.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    #expect(try await fixture.send(.status, from: phone).status?.allows(.agentTerminals) == true)
    let run = try await submit(fixture)
    let terminal = try await request(fixture, run, from: phone)
    #expect(terminal.title == "Unlock")
    let pending = try #require(terminal.request)
    #expect(pending.secret && pending.message == "Unlock the server")

    let watcher = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(watcher.id, setup: UUID())
    _ = try await fixture.runtime.execute(.grant(watcher.id, [.status, .projects, .execute]))
    let answer = RuntimeCommand.terminal(.answer(terminal.id, request: pending.id, .text("open sesame")))
    #expect(try await fixture.send(answer, from: watcher).error != nil)
    #expect(try await fixture.send(answer, from: phone).error == nil)

    let done = try await fixture.wait(run.id, for: .completed)
    let text = done.events.filter { $0.kind == .text }.map(\.text).joined()
    #expect(text.hasPrefix("answered "))
    #expect(text.contains("length 11 [hidden]"))
    if isolated {
        let start = try #require(fixture.dockerLog().first { $0.hasPrefix("run ") })
        #expect(start.contains("source=\(fixture.root.path)/rxcode-service,"))
        #expect(start.contains("source=\(fixture.root.path)/mcp/"))
        let exec = try #require(fixture.dockerLog().first { $0.hasPrefix("exec --interactive --tty ") })
        #expect(exec.contains("/agents/") && exec.contains(" rxcode-\(run.id.uuidString.lowercased()) sh -c "))
        #expect(!fixture.dockerLog().contains { $0.contains("sesame") })
    }
    let journal = try String(
        contentsOf: fixture.root.appendingPathComponent("tasks/\(run.id.uuidString).json"), encoding: .utf8)
    #expect(!journal.contains("sesame"))
    // The run's terminals end with it.
    #expect((try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("mcp").path)).isEmpty)
    for _ in 0..<100 {
        let list = try await fixture.send(.terminal(.list(conversation: run.conversationID!.uuidString)), from: phone)
        if list.terminal?.terminals.allSatisfy(\.ended) == true { return }
        try await Task.sleep(for: .milliseconds(30))
    }
    Issue.record("The terminal is still running")
}

@Test func askModeApprovesTheCommandOnTheHost() async throws {
    let fixture = try Fixture(terminalAdapter: adapter)
    defer { fixture.cleanup() }
    let run = try await submit(fixture, mode: .ask)
    let waiting = try await fixture.wait(run.id, for: .waiting)
    let pending = try #require(waiting.pending)
    #expect(pending.detail.hasPrefix("Run in a terminal: read -rsp"))
    _ = try await fixture.runtime.execute(.decide(run.id, approval: pending.id, allow: false))
    _ = try await fixture.wait(run.id, for: .failed)
    #expect(try await fixture.runtime.execute(.terminal(.list(conversation: run.conversationID!.uuidString))).terminal?.terminals.isEmpty == true)
}

@Test func runtimeWithoutAdapterOffersNoTerminals() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    #expect(try await fixture.runtime.execute(.status).status?.supports(.agentTerminals) == false)
}
