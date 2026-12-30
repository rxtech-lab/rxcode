import RuntimeProtocol
import RxCodeCore
import SwiftUI

extension RuntimeDirectory {
    /// Update a single field. Older runtimes only support replacing the full profile,
    /// so read it again first and preserve independent edits and local avatar choices.
    func saveMemory(_ memory: String?, for agent: RuntimeAgent, on machine: ExecutionMachine,
                    request: RuntimeAgentRequest) async throws -> RuntimeAgent {
        guard let status = statuses[machine.id], AgentPage.memory.isAvailable(on: status) else {
            throw RuntimeFailure("This device cannot edit memory on this runtime.")
        }
        if status.allows(.agentMemory) {
            let reply = try await request(.saveAgentMemory(agent.id, memory: memory, expected: agent.memory))
            guard let updated = reply.agents?.first(where: { $0.id == agent.id }), updated.memory == memory else {
                throw RuntimeFailure("Memory update was not confirmed. Refresh to check the saved text.")
            }
            return updated
        }
        guard var latest = try await request(.agents).agents?.first(where: { $0.id == agent.id }) else {
            throw RuntimeFailure("This agent is no longer available.")
        }
        guard latest.memory == agent.memory else {
            throw RuntimeFailure("Memory changed on another device. Reload before saving.")
        }
        if !status.supports(.agentAvatars) {
            latest.petLookId = agents[machine.id]?.first(where: { $0.id == agent.id })?.petLookId
        }
        latest.memory = memory
        _ = try await request(.saveAgent(latest))
        return latest
    }
}

extension AgentMemorySource {
    /// The memory of an agent on a paired runtime, for the same views as an agent on a Mac.
    init(machine: ExecutionMachine, agent: RuntimeAgent, directory: RuntimeDirectory, request: @escaping RuntimeAgentRequest) {
        let hasDatabase = directory.statuses[machine.id]?.allows(.agentMemoryDatabase) == true
        self.init(
            id: machine.id + ":" + agent.id.uuidString, agent: agent.id, name: agent.name,
            tint: Color(hex: agent.colorHex ?? AgentProfile.palette[0]), host: machine.name,
            isConnected: { directory.routes[machine.id] != nil }, hasDatabase: hasDatabase
        ) { command, _ in
            guard hasDatabase else {
                return try await Self.legacy(command, agent: agent.id, machine: machine, directory: directory, request: request)
            }
            guard let memory = try await request(.agentMemory(agent.id, command)).memory else {
                throw RuntimeFailure("Missing memory response")
            }
            return memory
        }
    }

    /// Older runtimes keep one text per agent. Show it as one note with the agent's ID, as newer runtimes do.
    private static func legacy(_ command: AgentMemoryRequest, agent id: UUID, machine: ExecutionMachine,
                               directory: RuntimeDirectory, request: RuntimeAgentRequest) async throws -> AgentMemoryReply {
        guard var profile = try await request(.agents).agents?.first(where: { $0.id == id }) else {
            throw RuntimeFailure("This agent is no longer available.")
        }
        let text: String?
        switch command {
        case .notes: text = profile.memory
        case .addNote(let content, _): text = [profile.memory, content].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .updateNote(_, let content, _): text = content
        case .deleteNote: text = nil
        case .collections, .documents, .graph, .changeGraph:
            throw RuntimeFailure("Update the runtime to use this memory.")
        }
        if command.changesMemory {
            profile = try await directory.saveMemory(text, for: profile, on: machine, request: request)
        }
        guard let saved = profile.memory, !saved.isEmpty else { return .init(notes: []) }
        var note = AgentMemoryNote(id: id, agentId: id, content: "", createdAt: .distantPast, updatedAt: .distantPast)
        note.content = saved
        return .init(notes: [note])
    }
}
