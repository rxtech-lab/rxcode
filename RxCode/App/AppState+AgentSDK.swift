import AgentManagementUI
import Foundation
import RxAgentClients
import RxCodeCore

extension AppState {
    /// Global override key for SDK execution. When explicitly set to `false`,
    /// all three CLI providers roll back to their legacy services.
    static let useAgentSDKDefaultsKey = "UseAgentSDK"

    /// Per-provider rollout keys so Claude Code, ACP/Antigravity, and Codex can
    /// be enabled or rolled back independently for subsequent requests.
    static func useAgentSDKProviderDefaultsKey(for provider: AgentProvider) -> String {
        "UseAgentSDK.\(provider.rawValue)"
    }

    static var isAgentSDKEnabled: Bool {
        if let explicit = UserDefaults.standard.object(forKey: useAgentSDKDefaultsKey) as? Bool {
            return explicit
        }
        return true
    }

    static func isAgentSDKEnabled(
        for provider: AgentProvider,
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard provider == .claudeCode || provider == .acp || provider == .codex else {
            return false
        }
        if let envValue = environment["RXCODE_AGENT_SDK_PROVIDER"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envValue.isEmpty
        {
            if envValue.lowercased() == "none" || envValue.lowercased() == "legacy" {
                return false
            }
            if envValue.lowercased() == "all" {
                return true
            }
            return AgentProvider(rawValue: envValue) == provider
        }
        let providerKey = useAgentSDKProviderDefaultsKey(for: provider)
        if let providerExplicit = defaults.object(forKey: providerKey) as? Bool {
            return providerExplicit
        }
        if let globalExplicit = defaults.object(forKey: useAgentSDKDefaultsKey) as? Bool {
            return globalExplicit
        }
        // All three providers now default to RxAgentSDK 1.8.0 execution (with
        // Codex pre-submission MCP verification and ManagedProcess lifetime watchers).
        return true
    }

    /// Populate `agentBackendOverrides` with the SDK-backed implementations
    /// according to the active per-provider rollout settings.
    ///
    /// Existing in-flight turns keep the backend bound in `activeTurnBackends`
    /// when they started; changes here affect only subsequent requests.
    func installSDKBackendsIfEnabled() {
        let manager = agentClientManager
        let backends = SDKBackendFactory.makeBackends(
            permissionServer: permission,
            manager: manager,
            claudeBinary: { [claude] in
                if let managed = await MainActor.run(body: { manager.nativeInstallation(for: .claude)?.executablePath }) {
                    return managed
                }
                return await claude.findClaudeBinary()
            },
            codexBinary: { [codex] in
                if let managed = await MainActor.run(body: { manager.nativeInstallation(for: .codex)?.executablePath }) {
                    return managed
                }
                return await codex.findCodexBinary()
            }
        )
        for provider in [AgentProvider.claudeCode, .acp, .codex] {
            if Self.isAgentSDKEnabled(for: provider), let backend = backends[provider] {
                agentBackendOverrides[provider] = backend
            } else {
                agentBackendOverrides.removeValue(forKey: provider)
            }
        }
    }
}
