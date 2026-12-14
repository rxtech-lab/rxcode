import AgentManagementUI
import Foundation
import RxAgentClients
import RxAgentCore
import RxCodeCore

/// What an Agent settings install or update targets.
enum AgentClientInstallTarget: Identifiable, Equatable {
    /// Claude Code, Codex or an installed ACP profile managed by `AgentClientManager`.
    case client(AgentClientID, name: String)
    /// The official Google Antigravity CLI (`agy`).
    case antigravity
    /// An ACP registry entry, optionally replacing an installed profile.
    case registry(ACPRegistryEntry, replacingProfileID: String?)

    var id: String {
        switch self {
        case .client(let clientID, _): "client-\(clientID.rawValue)"
        case .antigravity: "antigravity"
        case .registry(let entry, let profileID): "registry-\(entry.id)-\(profileID ?? "new")"
        }
    }

    var displayName: String {
        switch self {
        case .client(_, let name): name
        case .antigravity: "Google Antigravity"
        case .registry(let entry, _): entry.name
        }
    }

    fileprivate var downloadKind: DownloadCenter.Kind {
        switch self {
        case .client(let clientID, _):
            clientID == .claudeCode || clientID == .codex ? .agentRuntime : .acpAgent
        case .antigravity: .agentRuntime
        case .registry: .acpAgent
        }
    }
}

extension AppState {
    /// Icon for the official Google Antigravity client, from the ACP registry.
    var antigravityIconURL: String? {
        primaryAntigravityClient?.iconURL
            ?? acpRegistry?.agents.first(where: { $0.id == "antigravity-acp" })?.icon
    }

    /// Starts an agent client install or update in the background. Progress, cancellation
    /// and failures are reported in the Downloads window, which opens automatically.
    func startAgentClientInstall(
        _ target: AgentClientInstallTarget,
        version: String,
        completion: (@MainActor (Result<String, Error>) -> Void)? = nil
    ) {
        let manager = agentClientManager
        let title = version == "latest" || version.isEmpty
            ? target.displayName
            : "\(target.displayName) \(version)"
        Task { @MainActor in
            do {
                try await DownloadCenter.track(title, kind: target.downloadKind) { item in
                    let report: @Sendable (ClientTransfer) -> Void = { transfer in
                        let hasBytes = transfer.bytes > 0 || (transfer.total ?? 0) > 0
                        DownloadCenter.update(
                            item,
                            phase: hasBytes || transfer.fraction != nil ? .downloading : .preparing,
                            receivedBytes: hasBytes ? transfer.bytes : nil,
                            totalBytes: transfer.total
                        )
                    }
                    switch target {
                    case .client(let clientID, _):
                        try await manager.install(clientID: clientID, version: version, progress: report)
                    case .antigravity:
                        _ = try await self.updateAntigravityOfficialCLI { report(ClientTransfer($0)) }
                    case .registry(let entry, let profileID):
                        _ = try await manager.installRegistryAgent(
                            entry,
                            version: version == "latest" ? nil : version,
                            replacing: profileID,
                            progress: report
                        )
                    }
                    DownloadCenter.update(item, phase: .installing)
                }
                await manager.refresh(checkUpdates: false)
                await self.handleAgentClientManagerRevisionChange()
                completion?(.success(title))
            } catch is CancellationError {
                return
            } catch {
                completion?(.failure(error))
            }
        }
    }
}
