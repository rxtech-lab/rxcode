import AgentManagementUI
import Foundation
import RxAgentClients
import RxAgentCore
import RxCodeCore

/// AppState holds the observable results. Both picker requests and mobile sync
/// share the same in-flight probe and expiry for each host provider.
@MainActor
final class LocalModelDiscovery {
    enum Client: Hashable {
        case claude, codex, acp(String)
    }

    private var refreshAfter: [Client: Date] = [:]
    private(set) var running: [Client: Task<Void, Never>] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
    }

    deinit {
        for task in running.values { task.cancel() }
    }

    func invalidate(_ client: Client) {
        running.removeValue(forKey: client)?.cancel()
        refreshAfter[client] = nil
    }

    /// A live session may report a newer catalog while the probe is pending.
    func receivedCatalog(_ client: Client) {
        invalidate(client)
        refreshAfter[client] = now().addingTimeInterval(ModelDiscoveryPolicy.timeToLive)
    }

    /// Only a successful probe earns the full TTL. Back off briefly on failure
    /// because the host can broadcast many snapshots during one turn.
    @discardableResult
    func refresh<Value: Sendable>(
        _ client: Client, force: Bool = false,
        load: @escaping @MainActor () async -> Value,
        publish: @escaping @MainActor (Value) -> Bool
    ) -> Task<Void, Never>? {
        if let existing = running[client] { return existing }
        guard force || now() >= (refreshAfter[client] ?? .distantPast) else { return nil }
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await load()
            guard let self, !Task.isCancelled else { return }
            self.running[client] = nil
            let success = publish(result)
            self.refreshAfter[client] = self.now().addingTimeInterval(success ? ModelDiscoveryPolicy.timeToLive : 60)
        }
        running[client] = task
        return task
    }
}

extension AppState {
    /// Refresh independently so a slow third-party ACP client never delays
    /// native models or the first snapshot delivered to a phone.
    func refreshLocalModelCatalogs() {
        guard !AppSupport.isTestProcess else { return }
        if claudeInstalled { startClaudeCatalog() }
        if codexInstalled { startCodexCatalog() }
        for client in acpClients where client.enabled {
            if Self.isAntigravityClient(client) && !antigravitySignedIn { continue }
            startACPCatalog(client)
        }
    }

    /// Retire both catalog and per-model lookups. A probe started under a
    /// previous account must never repopulate the new account's model list.
    func invalidateACPCatalog(_ id: String, clearModels: Bool = false) {
        accountGenerationByClient[id, default: 0] += 1
        localModelDiscovery.invalidate(.acp(id))
        for key in acpThinkingProbes.keys where key.hasPrefix("\(id)::") {
            acpThinkingProbes.removeValue(forKey: key)?.cancel()
        }
        acpThinkingLevelsByClient[id] = nil
        guard clearModels, let index = acpClients.firstIndex(where: { $0.id == id }) else { return }
        acpClients[index].models = []
        acpClients[index].modelConfigId = nil
        acpClients[index].modelOptions = nil
        acpClients[index].thinkingLevelsByModel = nil
        saveACPClients()
    }

    @discardableResult
    func startClaudeCatalog() -> Task<Void, Never>? {
        let directory = agentClientManager.activeAccountDirectory(for: .claude)
        let path = claudeBinaryPath
        return localModelDiscovery.refresh(.claude) { [claude] in
            let binary: String?
            if let path { binary = path } else { binary = await claude.findClaudeBinary() }
            guard let binary else { return (nil as String?, nil as ClaudeCodeServer.ModelCatalog?) }
            return (binary, await claude.modelCatalog(binary: binary, accountDirectory: directory))
        } publish: { [weak self] result in
            guard let self, self.agentClientManager.activeAccountDirectory(for: .claude) == directory else { return false }
            let (binary, catalog) = result
            self.claudeBinaryPath = binary
            self.claudeInstalled = binary != nil
            guard let binary else {
                self.claudeModels = []
                self.claudeEffortsByModel = [:]
                return false
            }
            guard let catalog, !catalog.models.isEmpty else {
                if self.claudeModels.isEmpty {
                    self.claudeModels = ClaudeCodeClient(binaryPath: binary).fallbackModels.map {
                        AgentModel(provider: .claudeCode, id: $0.id, displayName: $0.displayName,
                                   description: $0.modelDescription ?? "")
                    }
                }
                return false
            }
            self.claudeModels = catalog.models
            self.claudeEffortsByModel = catalog.efforts
            // The SDK backend cannot apply a Claude CLI fast-mode override.
            self.fastModeDefaults[.claudeCode] = nil
            return true
        }
    }

    @discardableResult
    func startCodexCatalog() -> Task<Void, Never>? {
        let directory = agentClientManager.activeAccountDirectory(for: .codex)
        let path = codexBinaryPath
        let generation = accountGenerationByClient["codex", default: 0]
        return localModelDiscovery.refresh(.codex) { [codex] in
            await codex.fetchModelOptions(binary: path, accountDirectory: directory, generation: generation)
        } publish: { [weak self] options in
            guard let self, self.agentClientManager.activeAccountDirectory(for: .codex) == directory,
                  !options.isEmpty else { return false }
            self.applyCodexCatalog(options)
            return true
        }
    }

    @discardableResult
    func startACPCatalog(_ client: ACPClientSpec, force: Bool = false) -> Task<Void, Never>? {
        guard client.enabled else { return nil }
        let id = client.id
        let profile = agentClientManager.profiles.first { $0.id == id }
        return localModelDiscovery.refresh(.acp(id), force: force) { [acp, store = agentClientManager.store] in
            if let profile {
                return await Self.discoverACPModels(profile, store: store)
            }
            return try? await acp.probeModelCatalog(spec: client, cwd: NSHomeDirectory())
        } publish: { [weak self] result in
            guard let self, let result, let config = result.model, !config.options.isEmpty,
                  self.agentClientManager.profiles.first(where: { $0.id == id }) == profile,
                  self.acpClients.contains(where: { $0.id == id && $0.enabled }) else { return false }
            self.applyDiscoveredACPModels(clientId: id, config: config, thinkingLevels: result.thinkingLevelsByModel)
            return true
        }
    }

    @concurrent
    private static func discoverACPModels(_ profile: ACPClientProfile, store: ACPClientStore) async -> ACPService.ModelProbeResult? {
        guard !Task.isCancelled, let client = try? store.makeClient(for: profile) else { return nil }
        let models = await client.availableModels(workingDirectory: URL(filePath: NSHomeDirectory()))
        let levels = models.reduce(into: [String: [ReasoningLevel]]()) { result, model in
            result[model.id] = model.reasoningLevels?.map(ReasoningLevel.init)
        }
        return .init(model: AgentEventBridge.acpModelConfig(models), thinkingLevelsByModel: levels)
    }
}
