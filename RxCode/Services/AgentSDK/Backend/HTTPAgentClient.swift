import Foundation
import RxAgentCore
import Synchronization

/// A turn-scoped SDK client for HTTP services with provider-specific wire formats.
/// The SDK groups in-process remote models under openAICompatible. The client ID
/// distinguishes Flowcy's native NDJSON transport from Chat Completions.
nonisolated final class HTTPAgentClient: AgentClient {
    let id: AgentClientID
    let displayName: String
    let provider: AgentProvider = .openAICompatible
    let capabilities: AgentCapabilities
    private let tasks = Mutex<[UUID: Task<Void, Never>]>([:])
    private let execute: @Sendable (AgentSendRequest, AsyncStream<AgentEvent>.Continuation) async throws -> Void

    init(id: AgentClientID, displayName: String, capabilities: AgentCapabilities = [.modelSelection],
         execute: @escaping @Sendable (AgentSendRequest, AsyncStream<AgentEvent>.Continuation) async throws -> Void) {
        self.id = id
        self.displayName = displayName
        self.capabilities = capabilities
        self.execute = execute
    }

    func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
        AsyncStream { output in
            let task = tasks.withLock { active in
                let task = Task { [self] in
                    defer {
                        tasks.withLock { $0[request.turnID] = nil }
                        output.finish()
                    }
                    do {
                        try Task.checkCancellation()
                        output.yield(.turnStarted(turnID: request.turnID))
                        try await execute(request, output)
                        if !Task.isCancelled { output.yield(.turnEnded(.init())) }
                    } catch {
                        if !Task.isCancelled { output.yield(.failed(.agentReported(error.localizedDescription))) }
                    }
                }
                active[request.turnID] = task
                return task
            }
            output.onTermination = { _ in task.cancel() }
        }
    }

    func cancel(turn: UUID) async {
        let task = tasks.withLock { $0[turn] }
        task?.cancel()
    }
}
