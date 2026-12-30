import RxCodeCore
import SwiftUI

/// Where an agent keeps its memory. This Mac, a paired Mac and a paired runtime
/// each supply one, so the views don't know which kind of agent they show.
public struct AgentMemorySource: Identifiable {
    public struct Scope: Identifiable, Hashable, Sendable {
        public let id: UUID
        public let name: String

        public init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }
    }

    public typealias Perform = @MainActor (AgentMemoryRequest, _ scope: UUID) async throws -> AgentMemoryReply

    /// Changes when the same agent's memory comes from another place, such as a different workspace.
    public let id: String
    public let agent: UUID
    public let name: String
    public let tint: Color
    let host: String?
    /// Read while a view renders, so that a new connection updates it.
    let isConnected: @MainActor () -> Bool
    /// False for a runtime from before document and graph memory.
    let hasDatabase: Bool
    /// Notes that the app already observes. Without them, the views ask for the notes and refresh them.
    let notes: (@MainActor () -> [AgentMemoryNote])?
    /// Projects with a separate memory for this agent.
    let scopes: (@MainActor () async throws -> [Scope])?
    public let perform: Perform

    public init(
        id: String, agent: UUID, name: String, tint: Color, host: String? = nil,
        isConnected: @escaping @MainActor () -> Bool = { true }, hasDatabase: Bool = true,
        notes: (@MainActor () -> [AgentMemoryNote])? = nil, scopes: (@MainActor () async throws -> [Scope])? = nil,
        perform: @escaping Perform
    ) {
        self.id = id
        self.agent = agent
        self.name = name
        self.tint = tint
        self.host = host
        self.isConnected = isConnected
        self.hasDatabase = hasDatabase
        self.notes = notes
        self.scopes = scopes
        self.perform = perform
    }

    /// Reads or changes the graph and returns its latest state.
    public func graph(_ change: AgentMemoryGraph.Change? = nil, scope: UUID? = nil) async throws -> AgentMemoryGraph {
        try await perform(change.map(AgentMemoryRequest.changeGraph) ?? .graph, scope ?? agent).graph ?? AgentMemoryGraph()
    }
}

extension EnvironmentValues {
    @Entry var agentMemoryPage: (@MainActor (AgentMemorySource) -> AnyView)?
}

extension View {
    /// The app's memory view, which draws the graph for its platform. Agents on a runtime use it too.
    public func agentMemoryPage<Page: View>(@ViewBuilder _ page: @escaping @MainActor (AgentMemorySource) -> Page) -> some View {
        environment(\.agentMemoryPage, { AnyView(page($0)) })
    }
}
