import Foundation
import RxCodeCore

/// Memory requests keep the operations and fields that apps already exchange.
extension AgentRequestPayload {
    /// Nil for `notes`, which arrive with the agent hub.
    public init?(memory request: AgentMemoryRequest, agent: UUID, scope: UUID) {
        let operation: Operation
        switch request {
        case .notes: return nil
        case .addNote: operation = .addMemory
        case .updateNote: operation = .updateMemory
        case .deleteNote: operation = .deleteMemory
        case .collections: operation = .memoryListCollections
        case .documents: operation = .memoryListDocuments
        case .graph: operation = .memoryReadGraph
        case .changeGraph: operation = .memoryApplyGraph
        }
        self.init(operation: operation, agentID: agent, memoryProjectID: scope)
        switch request {
        case .notes, .collections, .graph: break
        case .addNote(let content, let kind):
            memory = AgentMemoryNote(agentId: agent, content: content, kind: kind)
        case .updateNote(let id, let content, let kind):
            memoryID = id
            memory = AgentMemoryNote(id: id, agentId: agent, content: content, kind: kind ?? .note)
        case .deleteNote(let id): memoryID = id
        case .documents(let collection, let token):
            memoryCollection = collection
            memoryPageToken = token
        case .changeGraph(let change): graphChange = change
        }
    }

    /// Nil when this isn't a memory request, or a field is missing.
    public var memoryRequest: AgentMemoryRequest? {
        switch operation {
        case .addMemory: memory.map { .addNote(content: $0.content, kind: $0.kind) }
        case .updateMemory: memory.map { .updateNote(memoryID ?? $0.id, content: $0.content, kind: $0.kind) }
        case .deleteMemory: memoryID.map(AgentMemoryRequest.deleteNote)
        case .memoryListCollections: .collections
        case .memoryListDocuments: memoryCollection.map { .documents(collection: $0, pageToken: memoryPageToken) }
        case .memoryReadGraph: .graph
        case .memoryApplyGraph: graphChange.map(AgentMemoryRequest.changeGraph)
        default: nil
        }
    }
}
