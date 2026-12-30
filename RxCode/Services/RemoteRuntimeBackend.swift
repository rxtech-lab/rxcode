import Foundation
import RxAgentCore
import RuntimeProtocol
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
        var tools = Set<String>()
        try await RemoteAgentTurn(selection: selection, project: project, conversation: conversation)
            .run(prompt: turn.prompt, permissionMode: .init(turn.permissionMode)) { event in
                switch event {
                case .text(let text): output.yield(.textDelta(text))
                case .tool(let name):
                    // Older hosts report a label without a success or failure.
                    output.yield(.textDelta("\n\n\(name) · Tool outcome unavailable on this runtime.\n\n"))
                case .toolUpdate(let tool):
                    if tools.insert(tool.id).inserted {
                        output.yield(.messageEnded(id: nil, usage: nil))
                        output.yield(.toolCallStarted(id: tool.id, name: tool.name))
                    }
                    if let json = tool.inputJSON,
                       let input = try? JSONDecoder().decode([String: RxAgentCore.JSONValue].self, from: Data(json.utf8)) {
                        output.yield(.toolCallInput(id: tool.id, input: input))
                    }
                    if let failed = tool.failed {
                        output.yield(.toolCallResult(id: tool.id, content: tool.output ?? tool.name, isError: failed))
                    }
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
