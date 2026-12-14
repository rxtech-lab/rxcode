import Foundation
import RxAgentClients
import RxCodeCore

extension RxAgentClients.AgentRuntimeInstaller.Runtime: @retroactive Identifiable {
    public var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }
}

extension RxAgentClients.AgentRuntimeInstaller {
    /// Installs `runtime` through RxAgentSDK while tracking progress and cancellation
    /// in RxCode's Downloads window.
    func installTracked(
        _ runtime: Runtime,
        version: String,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws {
        let title = "\(runtime.displayName)\(version == "latest" ? "" : " \(version)")"
        try await DownloadCenter.track(title, kind: .agentRuntime) { item in
            try await self.install(runtime, version: version) { update in
                let phase: DownloadCenter.Phase = switch update.phase {
                case .resolving: .preparing
                case .downloading: .downloading
                case .verifying, .finalizing: .installing
                }
                DownloadCenter.update(
                    item,
                    phase: phase,
                    receivedBytes: update.downloadedBytes,
                    totalBytes: update.expectedBytes
                )
                progress?(update)
            }
        }
    }
}

extension RxAgentClients.AgentVersionCatalog {
    /// Resolves published package versions for an `ACPRegistryAgent` using the SDK catalog.
    func versions(for agent: RxCodeCore.ACPRegistryAgent) async throws -> [String] {
        if let distribution = agent.distribution.npx,
           let pinned = ACPPackageVersion.npx(distribution.package, version: agent.version) {
            let name = String(pinned.dropLast(agent.version.count + 1))
            return try await versions(from: .npm(name))
        }
        if let distribution = agent.distribution.uvx,
           let pinned = ACPPackageVersion.uvx(distribution.package, version: agent.version) {
            let name = String(pinned.dropLast(agent.version.count + 1))
            return try await versions(from: .pypi(name))
        }
        throw CatalogError.unsupportedDistribution
    }
}
