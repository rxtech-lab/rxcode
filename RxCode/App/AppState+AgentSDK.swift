import AgentManagementUI
import Foundation
import RxAgentClients
import RxCodeCore

extension AppState {
    func makeSDKBackends() -> [AgentProvider: any AgentBackend] {
        let manager = agentClientManager
        return SDKBackendFactory.makeBackends(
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

    }
}
