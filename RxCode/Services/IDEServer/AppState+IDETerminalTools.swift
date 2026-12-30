import Foundation
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore

// MARK: - Agent terminals

extension AppState {
    /// Terminal tools for agents that can reach the user. A teammate answers another agent instead.
    func agentTerminalTools(role: AgentToolRole, chatsWithUser: Bool) -> [IDETool] {
        guard chatsWithUser else { return [] }
        return AgentTerminalCenter.tools.filter { AgentToolRoles.denial(of: $0.name, role: role) == nil }
    }

    func handleAgentTerminalTool(
        _ name: String, agent: AgentProfile, arguments: JSONValue, sessionKey: String
    ) async throws -> JSONValue {
        let center = AgentTerminalCenter.shared
        // A session can get its final ID after it opened a terminal.
        let resolved = resolveCurrentSessionId(sessionKey)
        let conversation = await center.conversations().first { resolveCurrentSessionId($0) == resolved } ?? resolved
        let projectID = projectID(forPromptSession: sessionKey)
        let directory = projectID.flatMap { sessionProject(id: $0) }?.path ?? NSHomeDirectory()
        let mode = sessionStates[resolved]?.permissionMode ?? .default
        // Other clients stop a tool call after about a minute.
        let wait: Double = ideAgentProvider(for: sessionKey) == .claudeCode ? 600 : 50
        do {
            let text = try await center.call(
                name, arguments: arguments, conversation: conversation, directory: directory, askSeconds: wait,
                confirmOpen: { [weak self] command in
                    guard let self, mode != .plan else { return false }
                    if mode == .bypassPermissions { return true }
                    let title = arguments["title"]?.stringValue ?? ""
                    return await requestAgentConfirmation(
                        .init(title: title.isEmpty ? "Open a terminal?" : "Open a terminal for “\(title)”?",
                              message: command, confirmLabel: "Open"), sessionKey: sessionKey)
                },
                confirmInput: { [weak self] text in
                    guard let self, mode == .default || mode == .acceptEdits else { return true }
                    return await requestAgentConfirmation(
                        .init(title: "Type in the terminal?", message: text, confirmLabel: "Type"), sessionKey: sessionKey)
                },
                notify: { [weak self] terminal in
                    guard let self, let request = terminal.request else { return }
                    await hookManager.dispatchPermissionAsk(PermissionAskPayload(
                        toolUseId: request.id.uuidString, toolName: terminal.title, sessionId: resolveCurrentSessionId(sessionKey),
                        projectId: projectID, projectName: projects.first { $0.id == projectID }?.name))
                })
            return textResult(text)
        } catch let error as RuntimeFailure {
            throw IDEToolError.handlerFailed(error.message)
        }
    }

    /// Whether an agent or one of its helpers can still open a terminal for this conversation.
    func canChangeAgentTerminals(sessionID: String?) -> Bool {
        guard let sessionID, let owner = agentContext(forSession: sessionID) else { return false }
        return sessionStates[resolveCurrentSessionId(sessionID)]?.isStreaming == true
            || agentJobs(for: owner.agent.id).contains { $0.isAssignment && $0.status.isActive }
    }

    /// What the user does in the terminals of a conversation, here or on a paired phone.
    /// The main conversation also shows the terminals of its helpers.
    func performAgentTerminal(_ command: RuntimeTerminalCommand, sessionID: String) async throws -> RuntimeTerminalReply {
        let resolved = resolveCurrentSessionId(sessionID)
        guard agentContext(forSession: resolved) != nil else { throw RuntimeFailure("This conversation has no terminals.") }
        let center = AgentTerminalCenter.shared
        let visible = await center.conversations().filter {
            resolveCurrentSessionId($0) == resolved || helperPromptRelay(forSession: $0)?.conversation == resolved
        }
        return try await center.perform(command, conversations: visible)
    }
}
