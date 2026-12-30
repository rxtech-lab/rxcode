import Foundation
import RxCodeCore

/// Answers memory requests like a runtime that already has some of each kind.
enum AgentMemoryFixture {
    static func reply(to request: AgentMemoryRequest, agent: UUID) throws -> AgentMemoryReply {
        switch request {
        case .notes:
            return .init(notes: [
                .init(agentId: agent, content: "Check the macOS and iOS builds.", kind: .preference),
                .init(agentId: agent, content: "Always flag changes to the pairing protocol.", kind: .fact)
            ])
        case .collections:
            return .init(catalog: .init(activeStore: "SQLite", collections: [.init(name: "builds", count: 2)]))
        case .documents:
            return .init(page: .init(records: [
                .init(id: "build-214", revision: "1", document: ["platform": "macOS", "result": "passed"]),
                .init(id: "build-215", revision: "1", document: ["platform": "iOS", "result": "failed"])
            ], pageToken: nil))
        case .graph:
            var graph = AgentMemoryGraph()
            let release = AgentMemoryGraph.Entity(id: UUID(), name: "Release")
            let tests = AgentMemoryGraph.Entity(id: UUID(), name: "Export Test")
            try graph.apply(.saveEntity(release))
            try graph.apply(.saveEntity(tests))
            try graph.apply(.saveRelationship(.init(id: UUID(), source: release.id, target: tests.id, label: "depends on")))
            return .init(graph: graph)
        case .addNote, .updateNote, .deleteNote, .changeGraph:
            throw MemoryDatabaseError.missingNote
        }
    }
}
