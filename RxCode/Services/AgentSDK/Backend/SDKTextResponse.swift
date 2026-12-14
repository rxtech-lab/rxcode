import Foundation
import RxAgentCore

/// One-shot, tool-free requests for titles, summaries and reviews.
nonisolated enum SDKTextResponse {
    static func run(
        _ client: any AgentClient, prompt: String, model: String?,
        cwd: String = NSHomeDirectory(), timeout: Int = 90
    ) async -> String? {
        let request = AgentSendRequest(
            threadID: AgentThreadID(UUID()), prompt: prompt, workingDirectory: URL(filePath: cwd),
            model: model, permissions: DenyAllPermissions(), allowedTools: []
        )
        let result = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                var text = ""
                for await event in client.send(request) {
                    guard !Task.isCancelled else { return nil }
                    switch event {
                    case .textDelta(let delta): text += delta
                    case .failed, .toolCallStarted: return nil
                    case .turnEnded(let result):
                        guard !result.isBackgroundFollowUp else { continue }
                        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        return result.isError || value.isEmpty ? nil : value
                    default: break
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil { await client.cancel(turn: request.turnID) }
            return first
        }
        await client.endSession(thread: request.threadID)
        return Task.isCancelled ? nil : result
    }
}
