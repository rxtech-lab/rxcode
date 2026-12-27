import Foundation
import RxAgentCore
import RxCodeChatKit
import RxCodeCore

/// Runs chat turns on a paired Linux runtime. The runtime owns the agent process, its
/// working copy and its session. This Mac shows the reply and answers approvals.
nonisolated enum RemoteRuntimeBackend {
    static func make(permission: PermissionServer) -> SDKAgentBackend {
        SDKAgentBackend(provider: .remote, capabilities: RxCodeCore.AgentProvider.remote.staticCapabilities,
                        permissionServer: permission) { request in
            .init(HTTPAgentClient(id: "remote", displayName: "Remote Runtime") { turn, output in
                guard let project = request?.projectID, let selection = RemoteAgentSelection(turn.model) else {
                    throw IDEToolError.invalidArguments("Choose a remote runtime model.")
                }
                let conversation = turn.resumeSessionID.flatMap(UUID.init(uuidString:)) ?? UUID()
                output.yield(.sessionStarted(.init(nativeSessionID: conversation.uuidString, model: turn.model, advertisedTools: [])))
                try await run(turn, selection: selection, project: project, conversation: conversation, into: output)
            })
        }
    }

    @MainActor
    private static func run(_ turn: AgentSendRequest, selection: RemoteAgentSelection, project: UUID,
                            conversation: UUID, into output: AsyncStream<AgentEvent>.Continuation) async throws {
        try await RemoteAgentTurn(selection: selection, project: project, conversation: conversation)
            .run(prompt: turn.prompt) { event in
                switch event {
                case .text(let text): output.yield(.textDelta(text))
                case .tool(let name):
                    // The runtime reports that a tool ran, but not its input or output.
                    let id = UUID().uuidString
                    output.yield(.messageEnded(id: nil, usage: nil))
                    output.yield(.toolCallStarted(id: id, name: name))
                    output.yield(.toolCallInput(id: id, input: [:]))
                    output.yield(.toolCallResult(id: id, content: "", isError: false))
                }
            } approve: { id, detail in
                // Not "Bash": rules that allow a command on this Mac must not apply to a server.
                switch await turn.permissions.resolve(.init(
                    id: id.uuidString, toolName: "Remote Action", toolInput: ["command": .string(detail)],
                    mode: turn.permissionMode, threadID: turn.threadID, clientID: "remote")) {
                case .deny, .denyWithReason: false
                default: true
                }
            }
    }
}
