import Foundation
import RxAgentCore
import RuntimeProtocol
import RxCodeCore

struct PlanningToolPermissions: RxAgentCore.PermissionResolving {
    let canAskUser: Bool

    func resolve(_ request: RxAgentCore.PermissionRequest) async -> RxAgentCore.PermissionDecision {
        guard canAskUser else { return .deny }
        let input = request.toolInput.mapValues(AppJSON.init)
        if DebateTools.names.contains(request.toolName) { return .allow }
        if let ideTool = ACPService.ideToolName(in: ["title": .string(request.toolName), "rawInput": .object(input)]),
           DebateTools.names.contains(ideTool) {
            return .allow
        }
        return .deny
    }
}

/// Approvals of a turn other people can write to. Looking up the allowed servers needs none,
/// calling one goes to the owner, and everything else is refused without asking.
struct ChatOnlyPermissions: RxAgentCore.PermissionResolving {
    let provider: RxCodeCore.AgentProvider
    let owner: any RxAgentCore.PermissionResolving
    /// Nobody may be at the computer. The agent then says that it couldn't do it.
    var patience: Duration = .seconds(90)

    func resolve(_ request: RxAgentCore.PermissionRequest) async -> RxAgentCore.PermissionDecision {
        // The SDK reports Codex's MCP approvals as an edit, with the real tool in the input.
        let name = provider == .codex
            ? CodexAppServer.ideToolNameForApproval(request.toolInput.mapValues(AppJSON.init)) ?? "" : request.toolName
        let prefix = IDEToolRegistry.mcpToolPrefix
        let tool = name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : provider == .claudeCode ? "" : name
        // Turning commands or files on was the approval. The bridge refuses them in any other chat.
        if ComputerTool.names.contains(tool) { return .allow }
        guard ChatOnly.bridgeTools.contains(tool) else { return .deny }
        if MCPRouter.lookups.contains(tool) { return .allow }
        return await withTaskGroup(of: RxAgentCore.PermissionDecision.self) { group in
            group.addTask { await owner.resolve(request) }
            group.addTask {
                try? await Task.sleep(for: patience)
                return .deny
            }
            defer { group.cancelAll() }
            return await group.next() ?? .deny
        }
    }
}

/// Answers an SDK client's approval requests out of RxCode's existing
/// permission queue.
///
/// The SDK inverts RxCode's design: `PermissionServer` used to park a
/// continuation and wait for SwiftUI to call back into it, whereas an SDK
/// client simply awaits `resolve(_:)`. Both ends still want the same thing, so
/// this hands the request to `PermissionServer.requestDecision`, which is the
/// same entry point Codex and ACP approvals already use — one queue, one sheet,
/// one mobile fan-out, no second code path to keep in step.
struct SDKPermissionResolver: RxAgentCore.PermissionResolving {
    let server: PermissionServer
    /// RxCode's session key for the thread being approved. The SDK request
    /// carries an `AgentThreadID`, which the UI has no index for.
    let sessionKey: String
    let hasIDEBridge: Bool
    let provider: RxCodeCore.AgentProvider
    var sdkTurnID: UUID? = nil
    var inProcessToolNames: Set<String> = []

    func resolve(_ request: RxAgentCore.PermissionRequest) async -> RxAgentCore.PermissionDecision {
        let input = request.toolInput.mapValues(AppJSON.init)
        if skipsIDEApproval(toolName: request.toolName, input: input) {
            return .allow
        }
        // A question is answered, not approved: `requestDecision` keeps only
        // allow/deny, so the answers would be lost. The ask-user entry point
        // returns the `{questions, answers}` payload the card produced.
        if request.toolName == "AskUserQuestion" {
            let answers = await server.requestAskUserAnswers(
                toolUseId: request.id,
                sessionId: sessionKey,
                toolInput: input,
                sdkTurnID: sdkTurnID
            )
            return answers.map { .allowWithInput(SDKJSON($0)) } ?? .deny
        }
        let decision = await server.requestDecision(
            toolUseId: request.id,
            sessionId: sessionKey,
            toolName: request.toolName,
            toolInput: input,
            mode: RxCodeCore.PermissionMode(request.mode),
            sdkTurnID: sdkTurnID
        )
        return RxAgentCore.PermissionDecision(decision)
    }

    private func skipsIDEApproval(toolName: String, input: [String: AppJSON]) -> Bool {
        if inProcessToolNames.contains(toolName), IDEToolRegistry.toolNamesWithoutApproval.contains(toolName) { return true }
        guard hasIDEBridge else { return false }
        switch provider {
        case .codex:
            // The SDK reports Codex elicitations as Edit and carries the IDE identity in the input.
            guard let name = CodexAppServer.ideToolNameForApproval(input) else { return false }
            return IDEToolRegistry.toolNamesWithoutApproval.contains(name)
        case .acp:
            return ACPService.isIDEPermissionExempt(["title": .string(toolName), "rawInput": .object(input)])
        default:
            return IDEToolRegistry.skipsApproval(forQualifiedName: toolName)
        }
    }
}
