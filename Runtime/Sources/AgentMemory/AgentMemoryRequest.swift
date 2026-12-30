import Foundation

/// One operation on an agent's memory. The Mac, a paired phone and a paired
/// runtime all answer these, so every agent uses the same views.
public enum AgentMemoryRequest: Codable, Sendable {
    case notes
    case addNote(content: String, kind: AgentMemoryNote.Kind)
    case updateNote(UUID, content: String, kind: AgentMemoryNote.Kind?)
    case deleteNote(UUID)
    case collections
    case documents(collection: String, pageToken: String?)
    case graph
    case changeGraph(AgentMemoryGraph.Change)

    public var changesMemory: Bool {
        switch self {
        case .notes, .collections, .documents, .graph: false
        case .addNote, .updateNote, .deleteNote, .changeGraph: true
        }
    }
}

public struct AgentMemoryCatalog: Codable, Sendable {
    public let activeStore: String
    public let collections: [MemoryCollectionSummary]

    public init(activeStore: String, collections: [MemoryCollectionSummary]) {
        self.activeStore = activeStore
        self.collections = collections
    }
}

public struct AgentMemoryReply: Codable, Sendable {
    public var notes: [AgentMemoryNote]?
    public var catalog: AgentMemoryCatalog?
    public var page: MemoryDatabasePage?
    public var graph: AgentMemoryGraph?

    public init(
        notes: [AgentMemoryNote]? = nil, catalog: AgentMemoryCatalog? = nil,
        page: MemoryDatabasePage? = nil, graph: AgentMemoryGraph? = nil
    ) {
        self.notes = notes
        self.catalog = catalog
        self.page = page
        self.graph = graph
    }
}

extension AgentMemoryRequest {
    /// Answers document and graph requests. Notes live with the agent's profile, so its host answers those.
    public func database(
        _ documents: some AgentMemoryDocuments, store: String, graph: AgentGraphMemoryStore,
        scope: MemoryDatabaseScope, directory: URL
    ) async throws -> AgentMemoryReply {
        switch self {
        case .collections:
            let collections = try await documents.collections(scope).sorted { $0.name < $1.name }
            return .init(catalog: .init(activeStore: store, collections: collections))
        case .documents(let collection, let token):
            return .init(page: try await documents.search(.init(collection: collection, limit: 30, pageToken: token), scope: scope))
        case .graph: return .init(graph: try await graph.read(scope: scope, in: directory))
        case .changeGraph(let change): return .init(graph: try await graph.apply(change, scope: scope, in: directory))
        case .notes, .addNote, .updateNote, .deleteNote:
            throw MemoryValidation.invalid("This request is about memory notes.")
        }
    }
}

extension [AgentMemoryNote] {
    /// Applies a note request. The caller passes the notes of one agent.
    public mutating func apply(_ request: AgentMemoryRequest, agent: UUID) throws {
        switch request {
        case .addNote(let content, let kind): try add(content, kind: kind, source: .user, agent: agent)
        case .updateNote(let id, let content, let kind): try update(id, content: content, kind: kind)
        case .deleteNote(let id): try delete(id)
        case .notes, .collections, .documents, .graph, .changeGraph: break
        }
    }
}
