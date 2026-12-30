import Foundation

/// One durable thing an agent remembers: a preference, fact, decision or note.
/// Every note is injected into the agent's context on each turn, so the
/// agent keeps its memory across conversations, subagents and devices.
public struct AgentMemoryNote: Identifiable, Codable, Sendable, Hashable {
    public var id: UUID
    public var agentId: UUID
    public var content: String
    public var kind: Kind
    /// Who wrote the note: the user in the UI, or the agent through its tool.
    public var source: Source
    public var createdAt: Date
    public var updatedAt: Date

    public enum Kind: String, Codable, Sendable, CaseIterable, Hashable {
        case preference
        case fact
        case decision
        case note

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .note
        }

        public var systemImage: String {
            switch self {
            case .preference: "heart"
            case .fact: "info.circle"
            case .decision: "checkmark.seal"
            case .note: "note.text"
            }
        }
    }

    public enum Source: String, Codable, Sendable, Hashable {
        case user
        case agent

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Source(rawValue: raw) ?? .agent
        }
    }

    /// Longest note content kept.
    public static let contentLimit = 4000
    /// Notes kept per agent; the oldest are dropped first.
    public static let perAgentLimit = 200

    public init(
        id: UUID = UUID(),
        agentId: UUID,
        content: String,
        kind: Kind = .note,
        source: Source = .user,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.agentId = agentId
        self.content = String(content.prefix(Self.contentLimit))
        self.kind = kind
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey { case id, agentId, content, kind, source, createdAt, updatedAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        agentId = try c.decode(UUID.self, forKey: .agentId)
        content = (try? c.decodeIfPresent(String.self, forKey: .content)) ?? ""
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .note
        source = (try? c.decodeIfPresent(Source.self, forKey: .source)) ?? .agent
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? .now
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
    }

    /// Keeps at most `perAgentLimit` notes for each agent, newest first.
    public static func pruned(_ notes: [AgentMemoryNote]) -> [AgentMemoryNote] {
        var counts: [UUID: Int] = [:]
        return notes.sorted { $0.updatedAt > $1.updatedAt }.filter { note in
            counts[note.agentId, default: 0] += 1
            return counts[note.agentId, default: 0] <= perAgentLimit
        }
    }
}

extension AgentMemoryNote {
    /// Characters of memory given to an agent on each turn. It lists older notes with its memory tool.
    public static let promptBudget = 8000

    /// What an agent reads about its notes on each turn.
    public static func promptSection(_ notes: [AgentMemoryNote]) -> String? {
        guard !notes.isEmpty else { return nil }
        var used = 0
        var lines: [String] = []
        for note in notes.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            let line = "- [\(note.kind.rawValue)] \(note.content.replacingOccurrences(of: "\n", with: " ")) (id: \(note.id.uuidString))"
            guard used + line.count <= promptBudget else { break }
            used += line.count
            lines.append(line)
        }
        let omitted = notes.count - lines.count
        var section = "# Your memory\n\nThese are notes you saved earlier. Treat them as true unless the user corrects them.\n" + lines.joined(separator: "\n")
        if omitted > 0 { section += "\n(\(omitted) older notes are not shown; list them with the memory tool.)" }
        return section
    }
}

extension MemoryDatabaseError {
    public static let missingNote = Self(.missing, "This memory note no longer exists.")
}

extension [AgentMemoryNote] {
    @discardableResult
    public mutating func add(_ content: String, kind: AgentMemoryNote.Kind, source: AgentMemoryNote.Source, agent: UUID) throws -> AgentMemoryNote {
        let note = AgentMemoryNote(agentId: agent, content: try Self.text(content), kind: kind, source: source)
        self = AgentMemoryNote.pruned([note] + self)
        return note
    }

    @discardableResult
    public mutating func update(_ id: UUID, content: String, kind: AgentMemoryNote.Kind?) throws -> AgentMemoryNote {
        guard let index = firstIndex(where: { $0.id == id }) else { throw MemoryDatabaseError.missingNote }
        // Older notes can exceed the limit. Editing one must not cut it.
        let limit = Swift.max(AgentMemoryNote.contentLimit, self[index].content.count)
        self[index].content = String(try Self.text(content).prefix(limit))
        if let kind { self[index].kind = kind }
        self[index].updatedAt = .now
        return self[index]
    }

    public mutating func delete(_ id: UUID) throws {
        guard contains(where: { $0.id == id }) else { throw MemoryDatabaseError.missingNote }
        removeAll { $0.id == id }
    }

    private static func text(_ content: String) throws -> String {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw MemoryValidation.invalid("A memory note can't be empty.") }
        return text
    }
}
