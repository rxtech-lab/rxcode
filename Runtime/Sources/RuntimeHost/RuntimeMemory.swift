import AgentMemory
import Foundation
import RuntimeProtocol

/// The memory of every agent on this host, in the same stores as on the Mac.
struct RuntimeMemory: AgentMemoryDocuments {
    let directory: URL
    let graph = AgentGraphMemoryStore()
    private let store: EmbeddedMemoryStore

    init(root: URL) {
        let directory = root.appendingPathComponent("memory", isDirectory: true)
        self.directory = directory
        // Opened by the first request, so that a broken database doesn't stop the runtime.
        store = EmbeddedMemoryStore {
            try Self.create(directory)
            return try SQLiteMemoryDatabase(directory: directory)
        }
    }

    private static func create(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    // A runtime never moves records to another database, so an agent keeps one generation.
    private func location(_ scope: MemoryDatabaseScope) -> MemoryDatabaseLocation {
        .init(scope: scope, generation: scope.project)
    }

    func collections(_ scope: MemoryDatabaseScope) async throws -> [MemoryCollectionSummary] {
        try await store.collections(at: location(scope))
    }
    func search(_ request: MemorySearch, scope: MemoryDatabaseScope) async throws -> MemoryDatabasePage {
        try await store.search(request, at: location(scope))
    }
    func insert(_ request: MemoryInsert, scope: MemoryDatabaseScope) async throws -> MemoryInsertReceipt {
        try await store.insert(request, at: location(scope))
    }
    func update(_ request: MemoryUpdate, scope: MemoryDatabaseScope) async throws -> MemoryDatabaseRecord {
        try await store.update(request, at: location(scope))
    }
    func delete(_ request: MemoryDelete, scope: MemoryDatabaseScope) async throws -> MemoryInsertReceipt {
        try await store.delete(request, at: location(scope))
    }

    func answer(_ request: AgentMemoryRequest, agent: UUID) async throws -> AgentMemoryReply {
        if case .changeGraph = request { try Self.create(directory) }
        return try await request.database(
            self, store: MemoryDatabase.sqlite.title, graph: graph, scope: .profile(agent), directory: directory)
    }

    // MARK: Notes

    private func file(_ agent: UUID) -> URL {
        directory.appendingPathComponent("notes/\(agent.uuidString.lowercased()).json")
    }

    func notes(_ agent: UUID) throws -> [AgentMemoryNote] {
        let file = file(agent)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([AgentMemoryNote].self, from: Data(contentsOf: file))
    }

    func save(_ notes: [AgentMemoryNote], for agent: UUID) throws {
        let file = file(agent)
        try Self.create(directory)
        try Self.create(file.deletingLastPathComponent())
        try JSONEncoder().encode(notes).write(to: file, options: .atomic)
    }

    func remove(_ agent: UUID) async throws {
        let scope = MemoryDatabaseScope.profile(agent)
        try? FileManager.default.removeItem(at: file(agent))
        try await graph.remove(scope: scope, in: directory)
        // Don't create a database only to find it empty.
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(SQLiteMemoryDatabase.fileName).path)
        else { return }
        try await store.discard(location(scope))
    }
}

extension Runtime {
    /// Saved notes, plus the text that older apps keep in the agent's profile.
    /// That text is one note with the agent's own ID.
    func memoryNotes(_ agent: UUID) throws -> [AgentMemoryNote] {
        guard let profile = state.agents[agent] else { throw RuntimeFailure("Unknown agent") }
        var notes = try memory.notes(agent)
        if let text = profile.memory, !text.isEmpty {
            var note = AgentMemoryNote(id: agent, agentId: agent, content: "", createdAt: .distantPast, updatedAt: .distantPast)
            note.content = text
            notes.append(note)
        }
        return notes.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func saveMemoryNotes(_ notes: [AgentMemoryNote], for agent: UUID) throws {
        guard var profile = state.agents[agent] else { throw RuntimeFailure("Unknown agent") }
        let text = notes.first { $0.id == agent }?.content
        if text != profile.memory, text != nil || profile.memory?.isEmpty == false {
            profile.memory = text
            guard profile.prompt.utf8.count <= 65_000 else { throw RuntimeFailure("Agent memory is too long") }
            var next = state
            next.agents[agent] = profile
            try commit(next)
        }
        try memory.save(notes.filter { $0.id != agent }, for: agent)
    }

    func answerMemory(_ request: AgentMemoryRequest, agent: UUID) async throws -> AgentMemoryReply {
        guard state.agents[agent] != nil else { throw RuntimeFailure("Unknown agent") }
        do {
            switch request {
            case .notes: return .init(notes: try memoryNotes(agent))
            case .addNote, .updateNote, .deleteNote:
                var notes = try memoryNotes(agent)
                try notes.apply(request, agent: agent)
                try saveMemoryNotes(notes, for: agent)
                return .init(notes: try memoryNotes(agent))
            case .collections, .documents, .graph, .changeGraph:
                return try await memory.answer(request, agent: agent)
            }
        } catch let error as MemoryDatabaseError {
            throw RuntimeFailure(error.message)
        }
    }

    /// What an agent reads about its notes on each turn. Its profile already includes the older text.
    func memoryInstructions(_ agent: UUID) throws -> String {
        AgentMemoryNote.promptSection(try memory.notes(agent)).map { "\n\n" + $0 } ?? ""
    }

    // MARK: Tools

    /// One rxcode-ide server per run, with tools selected by the host for this role.
    func memoryBridge(for run: RuntimeRun, servers: [RuntimeResource], device: String? = nil) -> ToolBridge? {
        guard let serviceAdapter, run.submission.agent != nil || run.assignmentID != nil || !servers.isEmpty
        else { return nil }
        let turn = whatsAppRun(run.submission)
        let whatsApp = turn != nil
        let computer = (turn?.chat?.computerTools ?? []).map {
            ToolBridge.Tool(name: $0.rawValue, description: $0.description(group: turn?.chat?.group ?? true), schema: $0.schema,
                            readOnly: $0 == .read || $0 == .list)
        }
        guard !whatsApp || !servers.isEmpty || !computer.isEmpty else { return nil }
        let id = run.id
        let agent = run.submission.agent
        let chat = whatsApp ? [] : chatDefinitions(run, device: device)
        let memory = whatsApp || agent == nil || run.assignmentID != nil ? [] : [AgentMemoryTools.notes] + AgentMemoryTools.database
        let tools = (chat + memory).map { tool in
            ToolBridge.Tool(
                name: tool.name, description: Self.runtimeDescription(tool, run: run),
                schema: (try? JSONEncoder().encode(tool.inputSchema)) ?? Data("{}".utf8),
                readOnly: AgentMemoryTools.readNames.contains(tool.name)
                    || tool.name == AgentChatTools.projects.name || tool.name == AgentChatTools.threads.name)
        }
        let router = servers.isEmpty ? [] : RuntimeMCP.tools
        let bridge = try? ToolBridge(
            name: ToolBridge.memoryName, socket: ToolBridge.memorySocket(id, under: root), adapter: serviceAdapter, tools: tools + computer + router
        ) { [self] tool, arguments in
            if router.contains(where: { $0.name == tool }) {
                return try await callMCP(tool, arguments: arguments, servers: servers, id: id, device: device)
            }
            if computer.contains(where: { $0.name == tool }) {
                return try await callComputer(tool, arguments: arguments, id: id, device: device)
            }
            if chat.contains(where: { $0.name == tool }) {
                return try await callChatTool(tool, arguments: arguments, id: id, device: device)
            }
            guard let agent else { throw RuntimeFailure("Unknown agent") }
            return try await callMemory(tool, arguments: arguments, agent: agent, run: id)
        }
        memoryBridges[id] = bridge
        return bridge
    }

    private func callMemory(_ tool: String, arguments: Data, agent: UUID, run: UUID) async throws -> String {
        guard processes[run] != nil, state.agents[agent] != nil else { throw RuntimeFailure("This turn has ended.") }
        do {
            let arguments = try JSONDecoder().decode(JSONValue.self, from: arguments)
            guard tool == AgentMemoryTools.notes.name else {
                return try await AgentMemoryTools.call(
                    tool, arguments: arguments, scope: .profile(agent), documents: memory, graph: memory.graph,
                    directory: memory.directory)
            }
            let (result, updated) = try AgentMemoryTools.callNotes(arguments, agent: agent, notes: memoryNotes(agent))
            if let updated { try saveMemoryNotes(updated, for: agent) }
            return result
        } catch let error as MemoryDatabaseError {
            throw RuntimeFailure(AgentMemoryTools.failure(error))
        }
    }
}

extension ToolBridge {
    static let memoryName = "rxcode-ide"
    static let memoryInstructions = "\n\nMemory tools (\(memoryName)):\n" + AgentMemoryTools.guidance
}
