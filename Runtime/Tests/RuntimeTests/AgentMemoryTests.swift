import AgentMemory
import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

/// Stands in for the Go adapter.
private let adapter = """
    #!/usr/bin/env python3
    import socket, sys, threading
    s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[2])
    def up():
        for line in sys.stdin.buffer: s.sendall(line)
        s.shutdown(socket.SHUT_WR)
    threading.Thread(target=up, daemon=True).start()
    for line in s.makefile('rb'): sys.stdout.buffer.write(line); sys.stdout.buffer.flush()
    """

/// Claude, which saves a note, a document and a small graph.
private let client = """
    #!/usr/bin/env python3
    import json, subprocess, sys
    sys.stdin.readline()
    def emit(**x): print(json.dumps(x), flush=True)
    emit(type='system', subtype='init', session_id='session')
    config = json.loads(sys.argv[sys.argv.index('--mcp-config') + 1])['mcpServers']['rxcode-ide']
    p = subprocess.Popen([config['command']] + config['args'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    count = 0
    def rpc(method, params):
        global count
        count += 1
        p.stdin.write(json.dumps(dict(jsonrpc='2.0', id=count, method=method, params=params)) + '\\n'); p.stdin.flush()
        return json.loads(p.stdout.readline())['result']
    def tool(tool_name, failing=False, **arguments):
        result = rpc('tools/call', dict(name=tool_name, arguments=arguments))
        text = result['content'][0]['text']
        if result['isError'] != failing: raise SystemExit(text)
        return json.loads(text)
    names = {t['name'] for t in rpc('tools/list', {})['tools']}
    assert 'ide__agent_memory' in names and 'ide__memory_find_documents' in names and 'ide__memory_graph_find' in names
    tool('ide__agent_memory', action='add', kind='fact', content='The build machine is mango')
    saved = tool('ide__memory_insert_document', collection='tests', request_id='one', id='export', document=dict(status='failing', runs=3))
    page = tool('ide__memory_find_documents', collection='tests', filter=dict(runs={'$gt': 2}))
    assert page['records'][0]['document']['status'] == 'failing' and page['page_token'] is None
    error = tool('ide__memory_update_document', failing=True, collection='tests', id='export', revision='stale', set=dict(status='fixed'))
    assert error['code'] == 'revisionConflict' and error['current_revision'] == saved['revision']
    a, b = '11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222'
    tool('ide__memory_graph_save_entity', id=a, name='RxCode')
    tool('ide__memory_graph_save_entity', id=b, name='Linux')
    tool('ide__memory_graph_save_relationship', id=a, source=a, target=b, label='runs on')
    text = 'linked ' + str(len(tool('ide__memory_graph_find', query='Linux')['relationships']))
    emit(type='assistant', message=dict(id='m', role='assistant', content=[dict(type='text', text=text)]), session_id='session')
    emit(type='result', is_error=False, session_id='session')
    """

private func memory(_ fixture: Fixture, _ agent: UUID, _ request: AgentMemoryRequest) async throws -> AgentMemoryReply {
    try #require(try await fixture.runtime.execute(.agentMemory(agent, request)).memory)
}

@Test(arguments: [false, true]) func agentUsesEveryKindOfMemory(isolated: Bool) async throws {
    let fixture = try Fixture(isolated: isolated, terminalAdapter: adapter)
    defer { fixture.cleanup() }
    if isolated { try fixture.docker() }
    let file = fixture.root.appendingPathComponent("claude")
    try Data(client.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
    let other = RuntimeAgent(id: UUID(), name: "Other", instructions: "", provider: .claude, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    _ = try await fixture.runtime.execute(.saveAgent(other))
    // Even when the user approves each command, an agent can use its own memory, as on the Mac.
    let run = try #require(try await fixture.runtime.execute(
        .submit(.init(agent: agent.id, provider: .claude, prompt: "Remember", permissionMode: .ask))).runs?.first)
    let done = try await fixture.wait(run.id, for: .completed)
    #expect(done.events.filter { $0.kind == .text }.map(\.text).joined() == "linked 1")
    if isolated {
        let start = try #require(fixture.dockerLog().first { $0.hasPrefix("run ") })
        // Docker rejects a target that is mounted twice.
        #expect(start.components(separatedBy: "source=\(fixture.root.path)/rxcode-service,").count == 2)
        #expect(!start.contains("source=\(fixture.root.path)/memory"))
    }

    let notes = try #require(try await memory(fixture, agent.id, .notes).notes)
    #expect(notes.map(\.content) == ["The build machine is mango"] && notes.first?.source == .agent)
    #expect(try await fixture.runtime.memoryInstructions(agent.id).contains("mango"))
    let catalog = try #require(try await memory(fixture, agent.id, .collections).catalog)
    #expect(catalog.activeStore == "SQLite" && catalog.collections.first?.count == 1)
    #expect(try await memory(fixture, agent.id, .documents(collection: "tests", pageToken: nil)).page?.records.first?.id == "export")
    #expect(try await memory(fixture, agent.id, .graph).graph?.entities.count == 2)

    // Memory belongs to one agent.
    #expect(try await memory(fixture, other.id, .notes).notes?.isEmpty == true)
    #expect(try await memory(fixture, other.id, .collections).catalog?.collections.isEmpty == true)
    #expect(try await memory(fixture, other.id, .graph).graph?.entities.isEmpty == true)

    // It survives a restart and goes away with the agent.
    let restarted = try Runtime(root: fixture.root, providerDirectory: fixture.root)
    #expect(try await restarted.execute(.agentMemory(agent.id, .collections)).memory?.catalog?.collections.count == 1)
    _ = try await fixture.runtime.execute(.removeAgent(agent.id))
    await #expect(throws: RuntimeFailure.self) { try await fixture.runtime.execute(.agentMemory(agent.id, .notes)) }
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    #expect(try await memory(fixture, agent.id, .notes).notes?.isEmpty == true)
    #expect(try await memory(fixture, agent.id, .collections).catalog?.collections.isEmpty == true)
    #expect(try await memory(fixture, agent.id, .graph).graph?.entities.isEmpty == true)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("mcp").path).isEmpty)
}

@Test func notesIncludeTheTextFromOlderApps() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
    let long = String(repeating: "a", count: 9_000)
    agent.memory = long
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    let added = try #require(try await memory(fixture, agent.id, .addNote(content: " Prefers tea ", kind: .preference)).notes)
    #expect(added.map(\.content) == ["Prefers tea", long])
    #expect(added.last?.id == agent.id && added.first?.kind == .preference && added.first?.source == .user)

    // Editing the older text keeps all of it, and older apps still see it.
    _ = try await memory(fixture, agent.id, .updateNote(agent.id, content: "b" + long.dropFirst(), kind: nil))
    #expect(try await fixture.runtime.execute(.agents).agents?.first?.memory == "b" + long.dropFirst())
    let left = try #require(try await memory(fixture, agent.id, .deleteNote(agent.id)).notes)
    #expect(left.map(\.content) == ["Prefers tea"])
    #expect(try await fixture.runtime.execute(.agents).agents?.first?.memory == nil)

    await #expect(throws: RuntimeFailure.self) { try await memory(fixture, agent.id, .deleteNote(UUID())) }
    await #expect(throws: RuntimeFailure.self) { try await memory(fixture, agent.id, .addNote(content: " ", kind: .note)) }
    // Saving the profile leaves the notes alone.
    agent.memory = nil
    _ = try await fixture.runtime.execute(.saveAgentProfile(agent, expectedMemory: nil))
    #expect(try await memory(fixture, agent.id, .notes).notes?.count == 1)
}

@Test func memoryNeedsAgentAccess() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    #expect(try await fixture.send(.status, from: phone).status?.allows(.agentMemoryDatabase) == true)
    let entity = AgentMemoryGraph.Entity(id: UUID(), name: "Linux")
    #expect(try await fixture.send(.agentMemory(agent.id, .changeGraph(.saveEntity(entity))), from: phone).memory?.graph?.entities == [entity])
    #expect(try await fixture.send(.agentMemory(agent.id, .documents(collection: "bad name", pageToken: nil)), from: phone)
        .error?.contains("ASCII") == true)
    _ = try await fixture.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    #expect(try await fixture.send(.status, from: phone).status?.allows(.agentMemoryDatabase) == false)
    for request in [AgentMemoryRequest.notes, .graph, .changeGraph(.deleteEntity(entity.id))] {
        let reply = try await fixture.send(.agentMemory(agent.id, request), from: phone)
        #expect(reply.error != nil && reply.memory == nil)
    }
    #expect(!RuntimeCommand.agentMemory(agent.id, .graph).mutates)
    #expect(RuntimeCommand.agentMemory(agent.id, .deleteNote(agent.id)).mutates)
}
