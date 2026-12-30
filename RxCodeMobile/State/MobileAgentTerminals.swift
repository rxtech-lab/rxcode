import Foundation
import RuntimeProtocol
import RxCodeSync

/// Matches replies from the paired Mac to terminal requests from this phone.
@MainActor
final class MobileAgentTerminals {
    private var waiting: [UUID: CheckedContinuation<AgentTerminalResult, any Error>] = [:]

    func perform(_ command: RuntimeTerminalCommand, sessionID: String, state: MobileAppState) async throws -> RuntimeTerminalReply {
        let request = AgentTerminalRequest(sessionID: sessionID, command: command)
        let timeout = Task {
            // A sign-in return can take as long as the website needs.
            try await Task.sleep(for: .seconds(25))
            settle(request.id, .failure(MobileAgentRequestError.timedOut))
        }
        defer { timeout.cancel() }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting[request.id] = continuation
                if Task.isCancelled { return settle(request.id, .failure(CancellationError())) }
                Task {
                    do { try await state.sendAgentPayload(.agentTerminalRequest(request)) } catch {
                        settle(request.id, .failure(error))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.settle(request.id, .failure(CancellationError())) }
        }
        guard let reply = result.reply else { throw MobileAgentRequestError.failed(result.error ?? "") }
        return reply
    }

    func receive(_ result: AgentTerminalResult) { settle(result.id, .success(result)) }

    private func settle(_ id: UUID, _ result: Result<AgentTerminalResult, any Error>) {
        waiting.removeValue(forKey: id)?.resume(with: result)
    }
}
