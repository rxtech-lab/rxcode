import AgentManagementUI
import Foundation
import os
import RxAgentClients
import RxAgentCore
import RxAuthSwift
import RxCodeCore

extension AppState {
    // MARK: - Legacy Non-Secret Config Import

    /// Repeatable, offline-safe import of non-secret ACP client settings from
    /// RxCode's legacy `acp_clients.json` into `agentClientManager.store`.
    func runLegacyAgentConfigImportIfNeeded(legacySpecs: [ACPClientSpec]) {
        let importer = LegacyAgentConfigImporter(store: agentClientManager.store)
        do {
            let result = try importer.importLegacyClients(legacySpecs)
            incompleteMigratedClients = result.incompleteClients
            if result.importedCount > 0 {
                logger.info("[AgentClientManager] imported \(result.importedCount) legacy non-secret ACP profile(s)")
            }
        } catch {
            logger.warning("[AgentClientManager] legacy config import failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - SDK AgentClientManager Sync & Account-Switch Isolation

    /// Let shared discovery finish for other consumers when this view closes.
    func refreshAgentClientsFromView(checkUpdates: Bool = true) async {
        await Task { [agentClientManager] in
            await agentClientManager.refresh(checkUpdates: checkUpdates)
        }.value
    }

    /// Synchronize RxCode's observable provider state from the shared SDK `AgentClientManager`.
    /// Whenever an active account changes, invalidates stale pooled connections and bumps
    /// `accountGenerationByClient` so delayed discovery results from the old account are discarded.
    func syncFromAgentClientManager() async {
        // 1. Native runtimes (Claude Code & Codex)
        if let claudeInstall = agentClientManager.nativeInstallation(for: .claude) {
            claudeInstalled = true
            claudeBinaryPath = claudeInstall.executablePath
            claudeVersion = claudeInstall.version
            claudeSignedIn = agentClientManager.isSignedIn(for: .claudeCode)
        } else if agentClientManager.hasLoaded {
            claudeInstalled = false
            claudeBinaryPath = nil
            claudeVersion = nil
            claudeSignedIn = false
        }

        if let codexInstall = agentClientManager.nativeInstallation(for: .codex) {
            codexInstalled = true
            codexBinaryPath = codexInstall.executablePath
            codexVersion = codexInstall.version
            codexSignedIn = agentClientManager.isSignedIn(for: .codex)
        } else if agentClientManager.hasLoaded {
            codexInstalled = false
            codexBinaryPath = nil
            codexVersion = nil
            codexSignedIn = false
        }

        let revision = agentClientManager.revision
        await refreshCodexDefaultIdentity()
        guard revision == agentClientManager.revision, !Task.isCancelled else { return }

        // 2. Google Antigravity
        if let agy = agentClientManager.antigravity {
            antigravityInstallation = agy
        }

        // 3. ACP Registry catalog
        if !agentClientManager.catalog.isEmpty {
            acpRegistry = Self.makeLegacyACPRegistry(from: agentClientManager.catalog)
        }

        // 4. Sync SDK `ACPClientProfile`s into `acpClients` while preserving discovered model metadata.
        var mergedACP: [ACPClientSpec] = []
        let existingByID = Dictionary(uniqueKeysWithValues: acpClients.map { ($0.id, $0) })

        // Keep official Antigravity client entry if present so existing composer/model routing keeps working.
        if let existingAgy = acpClients.first(where: { Self.isAntigravityClient($0) }) {
            mergedACP.append(existingAgy)
        }

        for profile in agentClientManager.profiles {
            // Multiple profiles of one registry agent can have different accounts.
            mergedACP.append(Self.makeACPClientSpec(from: profile, preserving: existingByID[profile.id]))
        }

        // Preserve any non-migrated legacy clients if SDK store is still empty and migration has not run.
        if !mergedACP.isEmpty || !acpCatalogProfiles.isEmpty {
            let previousIDs = Set(acpClients.map(\.id))
            let newIDs = Set(mergedACP.map(\.id))
            acpClients = mergedACP
            if previousIDs != newIDs {
                reconcileACPUsageIntegrations()
            }
        }

        // 5. Detect account switches per client and invalidate stale connections/caches.
        let previousAccounts = lastObservedAccountKeyByClient
        let trackedClients: [(key: String, id: AgentClientID, provider: RxCodeCore.AgentProvider)] = [
            ("claude-code", .claudeCode, .claudeCode),
            ("codex", .codex, .codex),
            ("antigravity", .antigravity, .acp),
        ] + agentClientManager.profiles.map { profile in
            (profile.id, .acp(profile.installation.registryID ?? profile.id), .acp)
        }

        var changedProviders: Set<RxCodeCore.AgentProvider> = []
        var changedACPClientIDs: Set<String> = []
        for entry in trackedClients {
            let currentKey = activeAccountSignature(for: entry.id)
            // SDK account rows can be keyed by registry ID. Compare the actual
            // profile as well so separate installs of one agent stay isolated.
            let profileChanged: Bool
            if let previous = acpCatalogProfiles[entry.key],
               let current = agentClientManager.profiles.first(where: { $0.id == entry.key }) {
                profileChanged = previous.activeAccountID != current.activeAccountID
                    || previous.credentialID != current.credentialID
                    || previous.authMethodID != current.authMethodID
                    || previous.terminalMethodID != current.terminalMethodID
            } else {
                profileChanged = false
            }
            if let oldKey = previousAccounts[entry.key], oldKey != currentKey || profileChanged {
                accountGenerationByClient[entry.key, default: 0] += 1
                changedProviders.insert(entry.provider)
                if entry.provider == .acp {
                    changedACPClientIDs.insert(entry.key)
                }
            }
            lastObservedAccountKeyByClient[entry.key] = currentKey
        }

        syncACPCatalogs(changedAccounts: changedACPClientIDs)
        lastSyncedAgentManagerRevision = agentClientManager.revision

        if changedProviders.contains(.codex) {
            applyCodexCatalog([])
            let gen = accountGenerationByClient["codex", default: 0]
            Task { [weak self] in
                guard let self else { return }
                await self.loadCodexCatalog()
                guard self.accountGenerationByClient["codex", default: 0] == gen else { return }
                await self.refreshCodexRateLimitUsage()
            }
        }
        if changedProviders.contains(.claudeCode) {
            claudeModels = []
            let gen = accountGenerationByClient["claude-code", default: 0]
            Task { [weak self] in
                guard let self else { return }
                await self.loadClaudeCatalog()
                guard self.accountGenerationByClient["claude-code", default: 0] == gen else { return }
            }
        }
        for acpID in changedACPClientIDs {
            await acp.retireSessions(clientId: acpID)
        }

        // Refresh SDK backend registrations if manager revision changed.
        if !changedProviders.isEmpty || !changedACPClientIDs.isEmpty {
            sdkBackends = makeSDKBackends()
            scheduleMobileSnapshotBroadcast()
        }
    }

    /// Settings installs through the SDK, bypassing the legacy install-time probe.
    /// Discover once per enabled profile and refresh on launch or account changes.
    private func syncACPCatalogs(changedAccounts: Set<String>) {
        let profiles = Dictionary(uniqueKeysWithValues: agentClientManager.profiles.map { ($0.id, $0) })
        let removed = acpCatalogProfiles.keys.filter { profiles[$0] == nil }
        for id in removed {
            acpCatalogTasks.removeValue(forKey: id)?.cancel()
            acpThinkingLevelsByClient[id] = nil
            lastObservedAccountKeyByClient[id] = nil
        }
        if !removed.isEmpty { saveACPClients() }
        for profile in profiles.values {
            let id = profile.id
            guard let index = acpClients.firstIndex(where: { $0.id == id }) else { continue }
            let previous = acpCatalogProfiles[id]
            let accountChanged = changedAccounts.contains(id)
            let needsRetry = acpClients[index].models.isEmpty && acpCatalogTasks[id] == nil
            guard previous != profile || accountChanged || needsRetry else { continue }
            acpCatalogTasks.removeValue(forKey: id)?.cancel()
            if accountChanged {
                acpClients[index].models = []
                acpClients[index].modelOptions = nil
                acpClients[index].modelConfigId = nil
                acpClients[index].thinkingLevelsByModel = nil
                acpThinkingLevelsByClient[id] = nil
                saveACPClients()
            }
            guard profile.enabled else { continue }
            let store = agentClientManager.store
            acpCatalogTasks[id] = Task { [weak self] in
                let models = await Self.discoverACPModels(profile, store: store)
                guard !Task.isCancelled, let self else { return }
                self.acpCatalogTasks[id] = nil
                guard self.agentClientManager.profiles.contains(profile),
                      self.acpClients.contains(where: { $0.id == id && $0.enabled }),
                      !models.isEmpty else { return }
                let levels = models.reduce(into: [String: [ReasoningLevel]]()) { result, model in
                    result[model.id] = model.reasoningLevels?.map(ReasoningLevel.init)
                }
                self.applyDiscoveredACPModels(
                    clientId: id, config: AgentEventBridge.acpModelConfig(models), thinkingLevels: levels
                )
            }
        }
        acpCatalogProfiles = profiles
    }

    @concurrent
    private static func discoverACPModels(_ profile: ACPClientProfile, store: ACPClientStore) async -> [AgentModelOption] {
        guard !Task.isCancelled, let client = try? store.makeClient(for: profile) else { return [] }
        return await client.availableModels(workingDirectory: URL(filePath: NSHomeDirectory()))
    }

    func handleAgentClientManagerRevisionChange() async {
        guard agentClientManager.revision != lastSyncedAgentManagerRevision else { return }
        await syncFromAgentClientManager()
        await refreshAntigravityInstallation()
    }

    func loadCodexCatalog() async {
        let generation = accountGenerationByClient["codex", default: 0]
        let directory = agentClientManager.activeAccountDirectory(for: .codex)
        let options = await codex.fetchModelOptions(accountDirectory: directory)
        guard generation == accountGenerationByClient["codex", default: 0] else { return }
        applyCodexCatalog(options)
    }

    func applyCodexCatalog(_ options: [AgentModelOption]) {
        var levels: [String: [ReasoningLevel]] = [:]
        var defaults: [String: Bool] = [:]
        var seen = Set<String>()
        var union: [ReasoningLevel] = []
        codexModels = options.map { option in
            if let supported = option.reasoningLevels {
                let mapped = supported.map(ReasoningLevel.init)
                levels[option.id] = mapped
                union += mapped.filter { seen.insert($0.id).inserted }
            }
            defaults[option.id] = option.fastModeDefault
            return AgentModel(provider: .codex, id: option.id, displayName: option.displayName,
                              description: option.modelDescription ?? "")
        }
        codexLevelsByModel = levels
        fastModeDefaults[.codex] = defaults
        reasoningLevelsByProvider[.codex] = levels.isEmpty ? nil : union
    }

    // MARK: - Account Scope & Continuity Helpers

    func sdkClientID(for provider: RxCodeCore.AgentProvider, acpClientID: String? = nil) -> AgentClientID {
        switch provider {
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .acp:
            if let acpClientID, Self.isAntigravityClientID(acpClientID) {
                .antigravity
            } else if let profile = agentClientManager.profiles.first(where: { $0.id == acpClientID }) {
                // The SDK keys account and readiness rows by registry ID, while model keys use profile IDs.
                .acp(profile.installation.registryID ?? profile.id)
            } else {
                .acp(acpClientID ?? "")
            }
        case .localAgent: AgentClientID("local")
        case .flowcy: AgentClientID("flowcy")
        case .remote: AgentClientID("remote")
        }
    }

    func activeSessionScope(for provider: RxCodeCore.AgentProvider, acpClientID: String? = nil) -> String? {
        switch provider {
        case .claudeCode:
            return agentClientManager.activeAccountDirectory(for: .claude)?.standardizedFileURL.path
        case .codex:
            return agentClientManager.activeAccountDirectory(for: .codex)?.standardizedFileURL.path
        case .acp:
            guard let acpClientID, !acpClientID.isEmpty,
                  let profile = agentClientManager.profiles.first(where: {
                      $0.id == acpClientID || $0.installation.registryID == acpClientID
                  }),
                  let account = profile.activeAccount
            else { return nil }
            return agentClientManager.store.accountDirectory(for: account).standardizedFileURL.path
        case .localAgent, .flowcy, .remote:
            return nil
        }
    }

    // Codex login status often reports only "Logged in using ChatGPT".
    // Keep the default CLI lookup separate from named SDK accounts.
    private func refreshCodexDefaultIdentity() async {
        guard codexSignedIn, let binary = codexBinaryPath,
              agentClientManager.activeAccountIdentity(for: .codex) == nil,
              agentClientManager.activeAccountDirectory(for: .codex) == nil else {
            codexDefaultIdentity = nil
            return
        }
        let revision = agentClientManager.revision
        let email = await codex.defaultAccountIdentity(binary: binary)
        guard !Task.isCancelled, revision == agentClientManager.revision, codexSignedIn,
              binary == codexBinaryPath, agentClientManager.activeAccountDirectory(for: .codex) == nil else { return }
        codexDefaultIdentity = email.map { (revision, $0) }
    }

    /// A queued turn may be admitted while account discovery is still running.
    func nativeSessionForSend(provider: RxCodeCore.AgentProvider, threadID: String) async -> String? {
        if provider == .codex, agentBackendOverrides[.codex] == nil,
           sessionAccountIdentity(for: .codex) == nil {
            await refreshCodexDefaultIdentity()
        }
        return resumeSessionId(for: provider, threadId: threadID)
    }

    private func sessionAccountIdentity(for clientID: AgentClientID) -> String? {
        if let identity = agentClientManager.activeAccountIdentity(for: clientID) { return identity }
        guard clientID == .codex, codexSignedIn,
              agentClientManager.activeAccountDirectory(for: .codex) == nil,
              let cached = codexDefaultIdentity, cached.revision == agentClientManager.revision else { return nil }
        return cached.email
    }

    func activeAccountSignature(for clientID: AgentClientID) -> String {
        let accountID = agentClientManager.activeAccount(for: clientID)?.id.uuidString ?? "default"
        let identity = sessionAccountIdentity(for: clientID) ?? ""
        let signedIn = agentClientManager.isSignedIn(for: clientID) ? "1" : "0"
        return "\(accountID)|\(identity)|\(signedIn)"
    }

    func executionContext(
        for provider: RxCodeCore.AgentProvider,
        acpClientID: String?,
        cwd: String
    ) -> SessionExecutionContext {
        let canonicalClientID: String
        let sdkID = sdkClientID(for: provider, acpClientID: acpClientID)
        let requiresAuth: Bool
        let isSignedIn: Bool
        let isClientAvailable: Bool

        switch provider {
        case .claudeCode:
            canonicalClientID = "claude-code"
            requiresAuth = true
            isSignedIn = claudeSignedIn || agentClientManager.isSignedIn(for: .claudeCode)
            isClientAvailable = claudeInstalled || agentClientManager.nativeInstallation(for: .claude) != nil
        case .codex:
            canonicalClientID = "codex"
            requiresAuth = true
            isSignedIn = codexSignedIn || agentClientManager.isSignedIn(for: .codex)
            isClientAvailable = codexInstalled || agentClientManager.nativeInstallation(for: .codex) != nil
        case .acp:
            let resolvedID = acpClientID ?? ""
            canonicalClientID = resolvedID
            if Self.isAntigravityClientID(resolvedID) {
                requiresAuth = true
                isSignedIn = antigravitySignedIn || agentClientManager.isSignedIn(for: .antigravity)
                isClientAvailable = antigravityInstalled || agentClientManager.antigravity != nil
            } else {
                requiresAuth = false
                isSignedIn = agentClientManager.isSignedIn(for: sdkID)
                isClientAvailable = acpClients.contains { $0.id == resolvedID && $0.enabled }
                    || agentClientManager.profiles.contains {
                        $0.enabled && ($0.id == resolvedID || $0.installation.registryID == resolvedID)
                    }
            }
        case .localAgent:
            canonicalClientID = "local"
            requiresAuth = false
            isSignedIn = true
            isClientAvailable = true
        case .remote:
            // Accounts on the server are managed by the runtime.
            canonicalClientID = "remote"
            requiresAuth = false
            isSignedIn = true
            isClientAvailable = true
        case .flowcy:
            canonicalClientID = "flowcy"
            requiresAuth = true
            isSignedIn = self.isSignedIn
            isClientAvailable = true
        }

        let accountIdentity: String? = switch provider {
        case .flowcy:
            rxUser?.email ?? rxUser?.id
        default:
            sessionAccountIdentity(for: sdkID)
        }

        return SessionExecutionContext(
            provider: provider,
            clientID: canonicalClientID,
            sessionScope: activeSessionScope(for: provider, acpClientID: acpClientID),
            accountIdentity: accountIdentity,
            workingDirectory: cwd,
            requiresAuthentication: requiresAuth,
            isSignedIn: isSignedIn,
            isClientAvailable: isClientAvailable
        )
    }

    func recordScopedSessionForTurn(
        threadID: String,
        provider: RxCodeCore.AgentProvider,
        acpClientID: String?,
        nativeSessionID: String,
        cwd: String
    ) {
        guard agentBackendOverrides[provider] == nil, !threadID.isEmpty, !nativeSessionID.isEmpty else { return }
        let ctx = executionContext(for: provider, acpClientID: acpClientID, cwd: cwd)
        let ref = ScopedSessionReference(
            provider: provider,
            clientID: ctx.clientID,
            sessionScope: ctx.sessionScope,
            accountIdentity: ctx.accountIdentity,
            nativeSessionID: nativeSessionID,
            workingDirectory: ctx.workingDirectory
        )
        threadStore.recordScopedSession(localId: threadID, reference: ref)
    }

    // MARK: - Conversions between SDK & RxCodeCore ACP Types

    nonisolated static func makeLegacyACPRegistry(from entries: [ACPRegistryEntry]) -> ACPRegistry {
        let agents = entries.map { entry in
            let npx = entry.distribution.npx.map {
                ACPNpxDist(package: $0.package, args: $0.args, env: $0.env)
            }
            let uvx = entry.distribution.uvx.map {
                ACPUvxDist(package: $0.package, args: $0.args, env: $0.env)
            }
            let binary = entry.distribution.binary?.mapValues {
                ACPBinaryDist(archive: $0.archive, cmd: $0.cmd, args: $0.args, env: $0.env)
            }
            return ACPRegistryAgent(
                id: entry.id,
                name: entry.name,
                version: entry.version,
                description: entry.description,
                icon: entry.icon,
                distribution: ACPDistribution(npx: npx, uvx: uvx, binary: binary)
            )
        }
        return ACPRegistry(version: "1", agents: agents)
    }

    nonisolated static func makeACPClientSpec(
        from profile: ACPClientProfile,
        preserving existing: ACPClientSpec?
    ) -> ACPClientSpec {
        let item = profile.installation
        let launch: ACPClientSpec.LaunchKind
        switch item.launch {
        case .npx(let package, let args):
            launch = .npx(package: package, args: args, env: item.environment)
        case .uvx(let package, let args):
            launch = .uvx(package: package, args: args, env: item.environment)
        case .binary(let path, let args):
            launch = .binary(path: path, args: args, env: item.environment)
        case .custom(let command, let args):
            launch = .custom(command: command, args: args, env: item.environment)
        }
        return ACPClientSpec(
            id: profile.id,
            registryId: item.registryID,
            installedVersion: item.version,
            displayName: item.name,
            enabled: profile.enabled,
            launch: launch,
            models: existing?.models ?? [],
            modelOptions: existing?.modelOptions,
            thinkingLevelsByModel: existing?.thinkingLevelsByModel,
            modelConfigId: existing?.modelConfigId,
            modelEnvVar: existing?.modelEnvVar,
            extraEnv: item.extraEnvironment,
            extraArgs: item.extraArguments,
            iconURL: item.icon ?? existing?.iconURL,
            authMethodId: profile.authMethodID
        )
    }
}
