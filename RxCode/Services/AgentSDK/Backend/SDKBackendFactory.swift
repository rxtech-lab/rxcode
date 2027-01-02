import AgentManagementUI
import Foundation
import RxAgentClients
import RxAgentCore
import RuntimeProtocol
import RxCodeCore

/// Builds the RxAgentSDK-backed implementations for Claude Code, Codex, and ACP/Antigravity.
///
/// Obtains executable paths, configured clients, and active account directories
/// from the shared `AgentClientManager`. Never falls back to an unrelated ACP
/// client when an explicit client is missing or disabled.
enum SDKBackendFactory {
    static func makeBackends(
        permissionServer: PermissionServer,
        manager: AgentClientManager? = nil,
        claudeBinary: @escaping @Sendable () async -> String?,
        codexBinary: @escaping @Sendable () async -> String?
    ) -> [RxCodeCore.AgentProvider: any AgentBackend] {
        [
            .claudeCode: SDKAgentBackend(
                provider: .claudeCode,
                capabilities: RxCodeCore.AgentProvider.claudeCode.staticCapabilities,
                supportsSteering: AgentCapabilities.claudeCodeDefaults.contains(.steering),
                permissionServer: permissionServer,
                resolveClient: { request in
                    let accountDir: URL?
                    if let manager {
                        accountDir = await MainActor.run { manager.activeAccountDirectory(for: .claude) }
                    } else {
                        accountDir = nil
                    }
                    var arguments: [String]
                    if let request, request.isolatesClientMCP {
                        // The SDK supplies strict mode itself when it renders a bridge.
                        arguments = request.ideBridgeCommand == nil ? ["--strict-mcp-config"] : []
                    } else {
                        arguments = request?.ideBridgeCommand?.claudeArguments ?? []
                    }
                    let chatOnly = request?.toolPolicy.chatOnly == true
                    if chatOnly { arguments += ChatOnly.claudeArguments }
                    return .init(
                        ClaudeCodeClient(
                            binaryPath: await claudeBinary(),
                            accountDirectory: accountDir,
                            extraArguments: arguments,
                            environment: chatOnly ? ChatOnly.claudeEnvironment : [:]
                        )
                    )
                }
            ),
            .codex: SDKAgentBackend(
                provider: .codex,
                capabilities: RxCodeCore.AgentProvider.codex.staticCapabilities,
                supportsSteering: AgentCapabilities.codexDefaults.contains(.steering),
                permissionServer: permissionServer,
                resolveClient: { request in
                    let accountDir: URL?
                    if let manager {
                        accountDir = await MainActor.run { manager.activeAccountDirectory(for: .codex) }
                    } else {
                        accountDir = nil
                    }
                    let policy: CodexMCPVerificationPolicy?
                    let overrides: [String]
                    // The SDK verifier replaces the entire MCP table and rejects other servers.
                    // In normal chats, require just our bridge through Codex's per-server option.
                    let chatOnly = request?.toolPolicy.chatOnly == true
                    if let request, request.isolatesClientMCP {
                        overrides = chatOnly ? ChatOnly.codexOverrides : []
                        let requiresBridge = request.ideBridgeCommand != nil
                        policy = CodexMCPVerificationPolicy(
                            requiredBridgeName: requiresBridge ? "rxcode-ide" : nil,
                            allowsComputerUsePlugin: !request.isEphemeral && request.toolPolicy.role == .direct && !request.planMode,
                            disableRemoteFeatures: true,
                            computerUsePluginOnly: request.toolPolicy.role == .mainAgent
                        )
                    } else {
                        policy = nil
                        overrides = request.map {
                            codexClientOverrides(hasBridge: $0.ideBridgeCommand != nil,
                                                 allowsComputerUse: $0.toolPolicy.role == .direct && !$0.planMode)
                        } ?? []
                    }
                    return .init(
                        CodexClient(
                            binaryPath: await codexBinary(),
                            accountDirectory: accountDir,
                            // Design turns generate source in the reply while the project stays read-only.
                            sandbox: request?.isEphemeral == true || chatOnly ? .readOnly : .workspaceWrite,
                            configOverrides: overrides,
                            // SDK 1.9.2 replaces JSON-RPC errors with any collected stderr.
                            // Keep optional MCP handshake retries out of that channel.
                            environment: ProcessInfo.processInfo.environment["RUST_LOG"] == nil
                                ? ["RUST_LOG": "error,rmcp::transport::worker=off"] : [:],
                            mcpVerification: policy
                        )
                    )
                }
            ),
            .acp: SDKAgentBackend(
                provider: .acp,
                capabilities: RxCodeCore.AgentProvider.acp.staticCapabilities,
                permissionServer: permissionServer,
                resolveClient: { request in
                    // Discovery without a turn must never guess an arbitrary ACP client.
                    guard let spec = request?.acpSpec, request?.toolPolicy.chatOnly != true else { return nil }
                    guard spec.enabled else { return nil }

                    // Prefer the SDK manager's strict lookup so named accounts,
                    // Keychain credentials, and `sessionScope` are preserved.
                    if let manager {
                        let sdkID: AgentClientID = AppState.isAntigravityClient(spec)
                            ? .antigravity
                            : .acp(spec.id)
                        if let managed = await MainActor.run(body: { try? manager.client(for: sdkID) }) {
                            return .init(managed, acpClientID: spec.id)
                        }
                        if let registryID = spec.registryId,
                           let managed = await MainActor.run(body: { try? manager.client(for: .acp(registryID)) })
                        {
                            return .init(managed, acpClientID: spec.id)
                        }
                    }
                    guard let client = makeACPClient(spec) else { return nil }
                    return .init(client, acpClientID: spec.id)
                }
            ),
        ]
    }

    /// Preserve the dedicated Computer Use approval policy without replacing other plugins.
    nonisolated static func codexClientOverrides(hasBridge: Bool, allowsComputerUse: Bool) -> [String] {
        let plugin = CodexMCPVerificationPolicy.computerUsePluginID
        let server = CodexMCPVerificationPolicy.computerUseServerName
        let rule = allowsComputerUse ? #"default_tools_approval_mode="prompt""# : "enabled=false"
        var overrides = ["plugins.\(plugin).mcp_servers.\(server).\(rule)"]
        if hasBridge { overrides.append("mcp_servers.rxcode-ide.required=true") }
        return overrides
    }

    /// Translate a user-installed ACP agent into an SDK client.
    ///
    /// Returns `nil` for a spec whose launch method names nothing to run — a
    /// binary entry whose path was never filled in, say.
    nonisolated static func makeACPClient(_ spec: ACPClientSpec) -> ACPClient? {
        guard spec.enabled else { return nil }
        let id = AppState.isAntigravityClient(spec) ? AgentClientID.antigravity : AgentClientID.acp(spec.id)
        let isAntigravity = AppState.isAntigravityClient(spec)
        let capabilities: AgentCapabilities = isAntigravity ? .antigravityDefaults : .acpDefaults
        switch spec.launch {
        case .npx(let package, let args, let env):
            guard !package.isEmpty else { return nil }
            return ACPClient(
                npx: package,
                args: args + spec.extraArgs,
                env: env.merging(spec.extraEnv) { _, extra in extra },
                displayName: spec.displayName,
                id: id,
                modelEnvVar: spec.modelEnvVar,
                capabilities: capabilities
            )
        case .uvx(let package, let args, let env):
            guard !package.isEmpty else { return nil }
            return ACPClient(
                uvx: package,
                args: args + spec.extraArgs,
                env: env.merging(spec.extraEnv) { _, extra in extra },
                displayName: spec.displayName,
                id: id,
                modelEnvVar: spec.modelEnvVar,
                capabilities: capabilities
            )
        case .binary(let path, let args, let env):
            guard !path.isEmpty else { return nil }
            return ACPClient(
                binaryFile: URL(filePath: path),
                args: args + spec.extraArgs,
                env: env.merging(spec.extraEnv) { _, extra in extra },
                id: id,
                displayName: spec.displayName,
                modelEnvVar: spec.modelEnvVar,
                capabilities: capabilities,
                readTextFileCapability: !isAntigravity,
                writeTextFileCapability: !isAntigravity
            )
        case .custom(let command, let args, let env):
            guard !command.isEmpty else { return nil }
            return ACPClient(
                command: command,
                args: args + spec.extraArgs,
                env: env.merging(spec.extraEnv) { _, extra in extra },
                displayName: spec.displayName,
                id: id,
                modelEnvVar: spec.modelEnvVar,
                capabilities: capabilities,
                readTextFileCapability: !isAntigravity,
                writeTextFileCapability: !isAntigravity
            )
        }
    }
}
