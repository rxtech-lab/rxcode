import AppKit
import ExtensionFoundation
import Foundation
import Observation
import os
import RxAuthSwift
import RxCodeCore
import RxCodeExtensionBuild
import RxCodeExtensionDistribution
import RxCodeExtensionSDK

typealias ExtensionCatalogItem = CatalogExtensionRelease

@MainActor @Observable final class ExtensionCatalogController {
    static let shared = ExtensionCatalogController()
    private var catalogReleases: [ExtensionCatalogItem] = []
    private var catalogAccountID: String?
    private var onlineKeys = ExtensionTrust.rxlabPublicKeys
    var available: [ExtensionCatalogItem] {
        catalogAccountID == appState?.rxUser?.id ? catalogReleases : []
    }
    func release(for item: InstalledExtensionMetadata) -> ExtensionCatalogItem? {
        guard let verification = item.verification, !verification.blocked else { return nil }
        return available.first { $0.id == item.manifest?.id && $0.sha256 == verification.sha256 }
    }

    private(set) var installed: [String: InstalledExtensionMetadata] = [:]
    private(set) var disabledIDs = Set<String>()
    private(set) var unknownSigningKeyUpdates = Set<String>()
    private(set) var revocationsRefreshedAt: Date?
    private(set) var needsSystemEnablement = Set<String>()
    @ObservationIgnored private var approvalMonitor: AppExtensionPoint.Monitor?
    @ObservationIgnored private var approvedBundles = Set<String>()

    private func observeApprovals() {
        guard let approvalMonitor else { return }
        let current = withObservationTracking {
            Set(approvalMonitor.identities.map(\.bundleIdentifier))
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeApprovals() }
        }
        let previous = approvedBundles
        approvedBundles = current
        for (id, item) in installed where !disabledIDs.contains(id) && !pendingRemovals.contains(id)
            && item.verification?.blocked == false && installationWorkspace[id] == nil {
            let bundle = item.bundleIdentifier
            if current.contains(bundle) {
                guard needsSystemEnablement.remove(id) != nil || !previous.contains(bundle) else { continue }
                Task {
                    await refreshToolAvailability(id)
                    await refreshUsageForExtension(id)
                }
            } else if previous.contains(bundle) {
                needsSystemEnablement.insert(id)
                AgentExtensionRuntime.shared.closeSessions(bundleIdentifier: bundle)
                recordTools([], for: id, scope: nil)
            }
        }
    }
    private(set) var pendingRemovals = Set<String>()
    private(set) var jobs: [String: ExtensionRenderJob] = [:]
    private(set) var installStatus: [String: String] = [:]
    private(set) var toolRevision = 0
    private var closing = Set<String>()
    private var authorizedRoots: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "ExtensionToolRoots") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "ExtensionToolRoots") }
    }
    // Absolute paths remain single-checkout grants. This marker is never passed to a file API.
    private static let allProjects = "*"
    static var rendererRoot: URL { AppSupport.bundleScopedURL.appending(path: "ExtensionRendererRoot") }

    func coversAllProjects(_ id: String) -> Bool {
        authorizedRoots[id] == Self.allProjects && installed[id]?.manifest?.isMotionSwiftRenderer == true
    }

    private func activationRoot(_ id: String) -> URL? {
        guard let path = authorizedRoots[id] else { return nil }
        if coversAllProjects(id) { return Self.rendererRoot }
        return path.hasPrefix("/") ? URL(filePath: path) : nil
    }

    @ObservationIgnored private var backgroundWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private func finishBackgroundInstall(_ id: String) {
        backgroundInstalls.remove(id)
        for waiter in backgroundWaiters.removeValue(forKey: id) ?? [] { waiter.resume() }
    }

    @ObservationIgnored private var backgroundInstalls = Set<String>()
    @ObservationIgnored private var preparedSeeds = Set<String>()
    @ObservationIgnored private var sceneActivations: [URL: [String: Task<Void, Error>]] = [:]
    @ObservationIgnored private var usageActivations: [URL: [String: Task<Void, Error>]] = [:]
    @ObservationIgnored private var adapterActivations: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var adapterSeeds: [String: Task<Void, Error>] = [:]

    @ObservationIgnored private var service: ExtensionCatalogService?
    @ObservationIgnored private var starting: Task<ExtensionCatalogService, Error>?
    @ObservationIgnored private var policy: ExtensionRevocationStore?
    @ObservationIgnored private var installationWorkspace: [String: URL] = [:]
    @ObservationIgnored private var refreshing: Task<Void, Error>?
    @ObservationIgnored private let usageStates = NSHashTable<AppState>.weakObjects()
    @ObservationIgnored weak var appState: AppState? {
        didSet { if let appState { usageStates.add(appState) } }
    }
    private let logger = Logger(subsystem: "app.rxlab.flowcy.code", category: "Extensions")

    private func initialize() async throws -> ExtensionCatalogService {
        guard ExtensionPluginAPI.v2Enabled else { throw ExtensionVerificationError.unknownKey }
        if let service { return service }
        if let starting { return try await starting.value }
        let task = Task { try await makeService() }
        starting = task
        defer { starting = nil }
        let initialized = try await task.value
        service = initialized
        return initialized
    }

    private func makeService() async throws -> ExtensionCatalogService {
        do {
            approvalMonitor = try await AgentExtensionRuntime.shared.discoveryMonitor()
            observeApprovals()
        } catch {
            logger.error("Cannot observe macOS approvals: \(error.localizedDescription, privacy: .public)")
        }
        let support = AppSupport.bundleScopedURL
        let productionFile = support.appending(path: "extension-revocations.json")
        let primaryPolicy: ExtensionRevocationStore
        let authenticatedCatalog = FlowcyExtensionCatalog { [weak self] forceRefresh in
            await self?.catalogAccessToken(forceRefresh: forceRefresh)
        }
        let remote: FlowcyExtensionCatalog
        var catalogKeys = ExtensionTrust.rxlabPublicKeys
        let bundledPolicy: BundledExtensionPolicy?
        #if DEBUG
        let developmentPolicy = try ExtensionRevocationStore(file: support.appending(path: "DebugExtensions/extension-revocations.json"),
                                                             publicKey: ExtensionTrust.debugRevocationKey)
        try await developmentPolicy.migrateSignedBaseline(from: productionFile)
        if let key = ExtensionTrust.revocationPublicKey {
            primaryPolicy = try ExtensionRevocationStore(file: productionFile, publicKey: key)
        } else {
            primaryPolicy = developmentPolicy
        }
        let override = UserDefaults.standard.string(forKey: "RxCodeExtensionCatalogURL").flatMap(URL.init(string:))
        let isFixtureCatalog = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(override?.host?.lowercased() ?? "")
        if isFixtureCatalog { catalogKeys = ExtensionTrust.debugKeys }
        remote = override.map { FlowcyExtensionCatalog(testBaseURL: $0) } ?? authenticatedCatalog
        bundledPolicy = BundledExtensionPolicy(keyIDs: Set(ExtensionTrust.debugKeys.keys), store: developmentPolicy,
                                               useForCatalog: isFixtureCatalog)
        #else
        guard let key = ExtensionTrust.revocationPublicKey else { throw ExtensionVerificationError.unknownKey }
        primaryPolicy = try ExtensionRevocationStore(file: productionFile, publicKey: key)
        remote = authenticatedCatalog
        bundledPolicy = nil
        #endif
        onlineKeys = catalogKeys
        let service = ExtensionCatalogService(support: support, keys: ExtensionTrust.verificationKeys,
            revocations: primaryPolicy, catalog: remote, developerIDSignedKeys: ExtensionTrust.developerIDSignedKeys,
            catalogKeys: catalogKeys, bundledPolicy: bundledPolicy, activate: { [weak self] release in
                guard let self else { throw CancellationError() }
                try await self.activateForInstall(release)
            }, deactivate: { [weak self] release in
                try await self?.stopJobs(release.envelope.id)
                await AgentExtensionRuntime.shared.closeSessions(bundleIdentifier: release.envelope.id + ".service")
                try await Task.detached { try AgentExtensionDevelopment.unregister(release.container) }.value
            }, suspend: { [weak self] release in
                await AgentExtensionRuntime.shared.closeSessions(bundleIdentifier: release.envelope.id + ".service")
                try await self?.stopJobs(release.envelope.id)
            }, blocked: { [weak self] id in
                await self?.blockUsageProvider(id)
            })
        self.policy = bundledPolicy?.useForCatalog == true ? bundledPolicy?.store : primaryPolicy
        if let base = Bundle.main.url(forResource: "revocations", withExtension: "json", subdirectory: "BundledExtensions") {
            do {
                let signature = try String(contentsOf: base.appendingPathExtension("sig"), encoding: .utf8)
                try await service.seedBaseline(data: Data(contentsOf: base), signature: signature.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                logger.error("Bundled revocation baseline rejected: \(error.localizedDescription, privacy: .public)")
            }
        }
        return service
    }

    private func catalogAccessToken(forceRefresh: Bool) async -> String? {
        guard let auth = appState?.rxAuth, auth.isAuthenticated, let accountID = auth.user?.id else { return nil }
        let token = await auth.accessToken(forceRefresh: forceRefresh)
        guard appState?.rxAuth === auth, auth.isAuthenticated, auth.user?.id == accountID else { return nil }
        return token
    }

    private func blockUsageProvider(_ id: String) async {
        try? await stopJobs(id)
        AgentExtensionRuntime.shared.closeSessions(bundleIdentifier: id + ".service")
        for state in usageStates.allObjects {
            await state.markUsageExtension(id, manifest: installed[id]?.manifest, status: .blocked)
        }
    }

    func refresh() async throws {
        if let refreshing { return try await refreshing.value }
        let task = Task<Void, Error> {
            let service = try await initialize()
            try await loadInstalled(from: service)
            do {
                if !onlineKeys.isEmpty { try await service.refreshRevocations() }
            } catch {
                logger.error("Revocation refresh failed: \(error.localizedDescription, privacy: .public)")
            }
            revocationsRefreshedAt = await policy?.lastRefreshed
            try await loadInstalled(from: service)
            let accountID = appState?.rxUser?.id
            let releases: [ExtensionCatalogItem]
            do {
                releases = try await service.available()
            } catch {
                catalogReleases = []
                throw error
            }
            guard accountID == appState?.rxUser?.id else { throw CancellationError() }
            catalogAccountID = accountID
            catalogReleases = releases
            for release in releases where installed[release.id] != nil && ExtensionTrust.verificationKeys[release.keyId] == nil {
                unknownSigningKeyUpdates.insert(release.id)
            }
            for release in releases where ExtensionTrust.verificationKeys[release.keyId] != nil {
                await updateReferencedProvider(release, service: service)
            }
        }
        refreshing = task
        defer { refreshing = nil }
        try await task.value
    }

    private func updateReferencedProvider(_ release: ExtensionCatalogItem, service: ExtensionCatalogService) async {
        guard installationWorkspace[release.id] == nil, !disabledIDs.contains(release.id),
              installed[release.id]?.version != release.version else { return }
        let roots = usageStates.allObjects.flatMap { state in
            state.usageDashboard.integrations.compactMap { integration -> URL? in
                let owner = usageMetadata(integration.pluginID)?.manifest?.id ?? BundledUsageExtensions.releaseID(for: integration.pluginID)
                return owner == release.id ? state.usageExtensionWorkspace(for: integration) : nil
            }
        }
        let isAdapter = installed[release.id]?.manifest?.contributes.modelAdapters?.isEmpty == false
        guard let root = isAdapter ? AppSupport.bundleScopedURL : roots.first else { return }
        // Finish the offline seed before looking for its replacement, including on first launch.
        guard preparedSeeds.contains(release.id) || installed[release.id] != nil else { return }
        installationWorkspace[release.id] = root
        backgroundInstalls.insert(release.id)
        defer {
            installationWorkspace[release.id] = nil
            finishBackgroundInstall(release.id)
        }
        do {
            guard try await service.install(release, explicit: false) != nil else { return }
            preparedSeeds.insert(release.id)
            unknownSigningKeyUpdates.remove(release.id)
            try await loadInstalled(from: service)
            await refreshUsageForExtension(release.id)
        } catch { logger.debug("Extension update deferred: \(error.localizedDescription, privacy: .public)") }
    }

    private func loadInstalled(from service: ExtensionCatalogService) async throws {
        pendingRemovals = try await service.pendingRemovals()
        var items: [String: InstalledExtensionMetadata] = [:]
        var disabled = Set<String>()
        for release in try await service.installed() {
            let envelope = release.envelope
            if try await service.isDisabled(id: envelope.id) { disabled.insert(envelope.id) }
            guard let key = ExtensionTrust.verificationKeys[envelope.keyId] else { continue }
            // Verification labels are derived exclusively from local signature and binary checks.
            let blocked: Bool
            do { _ = try await service.verifiedForDisplay(id: envelope.id); blocked = false }
            catch ExtensionVerificationError.revoked { blocked = true }
            catch { logger.error("Cannot verify installed release: \(error.localizedDescription, privacy: .public)"); continue }
            let metadata = await Task.detached {
                let resources = release.container.appending(path: "Contents/Resources")
                let icon = resources.appending(path: "Icon.png")
                var item = InstalledExtensionMetadata(bundleIdentifier: envelope.id + ".service", name: release.manifest.name,
                    version: envelope.version, pluginAPIVersion: envelope.pluginApi,
                    readme: try? String(contentsOf: resources.appending(path: "README.md"), encoding: .utf8), readmeBaseURL: resources,
                    icon: FileManager.default.fileExists(atPath: icon.path) ? .image(icon) : .application(release.container),
                    containerURL: release.container, isDevelopment: false, manifest: release.manifest)
                item.verification = .init(keyId: envelope.keyId, fingerprint: ExtensionReleaseVerifier.digest(key),
                                          sha256: envelope.sha256, blocked: blocked, source: release.source.rawValue)
                return item
            }.value
            items[envelope.id] = metadata
        }
        installed = items
        disabledIDs = disabled
        needsSystemEnablement = needsSystemEnablement.filter { id in
            guard let item = items[id], !disabled.contains(id) else { return false }
            return !approvedBundles.contains(item.bundleIdentifier)
        }
    }

    func install(_ item: ExtensionCatalogItem, workspace: URL, allProjects: Bool = false) async throws {
        let service = try await initialize()
        guard let manifest = item.manifest, !allProjects || manifest.isMotionSwiftRenderer else {
            throw ExtensionVerificationError.invalidPayload
        }
        while backgroundInstalls.contains(item.id) {
            installStatus[item.id] = "Finishing background update…"
            await withCheckedContinuation { backgroundWaiters[item.id, default: []].append($0) }
            installStatus[item.id] = nil
            try Task.checkCancellation()
        }
        guard installationWorkspace[item.id] == nil else { throw ExtensionCatalogService.InstallError.busy }
        installationWorkspace[item.id] = workspace
        defer { installationWorkspace[item.id] = nil }
        installStatus[item.id] = "Downloading…"
        defer { installStatus[item.id] = nil }
        do {
            if installed[item.id]?.verification?.sha256 == item.sha256 {
                // A background update may have just completed without interactive permission review.
                try await service.setEnabled(true, id: item.id)
            } else {
                try await service.install(item, explicit: true) { [weak self] in
                    await self?.verifying(item.id)
                }
            }
        }
        catch ExtensionVerificationError.unknownKey {
            unknownSigningKeyUpdates.insert(item.id)
            throw ExtensionVerificationError.unknownKey
        }
        preparedSeeds.insert(item.id)
        unknownSigningKeyUpdates.remove(item.id)
        try await loadInstalled(from: service)
        if installed[item.id]?.manifest?.contributes.tools?.isEmpty == false {
            authorizedRoots[item.id] = allProjects ? Self.allProjects : workspace.standardizedFileURL.resolvingSymlinksInPath().path
        }
        installationWorkspace[item.id] = nil
        await refreshToolAvailability(item.id)
        await refreshUsageForExtension(item.id)
    }

    func setEnabled(_ enabled: Bool, id: String, workspace: URL? = nil, allProjects: Bool = false) async throws {
        guard !allProjects || installed[id]?.manifest?.isMotionSwiftRenderer == true else { throw ExtensionVerificationError.invalidPayload }
        let service = try await initialize()
        if enabled {
            let fallback = appState?.registeredWindows().compactMap { appState?.effectiveCwd(in: $0) }.first
            let isAdapter = installed[id]?.manifest?.contributes.modelAdapters?.isEmpty == false
            guard let root = isAdapter ? AppSupport.bundleScopedURL : workspace ?? fallback.map({ URL(filePath: $0) }) else {
                throw ExtensionBuildError("Open a project before enabling this extension.")
            }
            guard installationWorkspace[id] == nil else { throw ExtensionCatalogService.InstallError.busy }
            installationWorkspace[id] = root
        }
        defer { if enabled { installationWorkspace[id] = nil } }
        do { try await service.setEnabled(enabled, id: id) }
        catch {
            try? await loadInstalled(from: service)
            throw error
        }
        try await loadInstalled(from: service)
        if installed[id]?.manifest?.contributes.tools?.isEmpty == false {
            if enabled {
                authorizedRoots[id] = allProjects ? Self.allProjects : installationWorkspace[id]?.standardizedFileURL.resolvingSymlinksInPath().path
                installationWorkspace[id] = nil
            }
            await refreshToolAvailability(id)
        }
        if enabled {
            preparedSeeds.insert(id)
            await refreshUsageForExtension(id)
        }
        else {
            for state in usageStates.allObjects { await state.markUsageExtension(id, manifest: installed[id]?.manifest, status: .enable) }
        }
    }

    func uninstall(_ id: String) async throws {
        let service = try await initialize()
        let manifest = installed[id]?.manifest
        guard closing.insert(id).inserted else { throw ExtensionCatalogService.InstallError.busy }
        defer { closing.remove(id) }
        do { try await service.uninstall(id: id) }
        catch {
            pendingRemovals = try await service.pendingRemovals()
            if pendingRemovals.contains(id) { recordTools([], for: id, scope: nil) }
            throw error
        }
        recordTools([], for: id, scope: nil)
        authorizedRoots[id] = nil
        for state in usageStates.allObjects { await state.markUsageExtension(id, manifest: manifest, status: .install) }
        unknownSigningKeyUpdates.remove(id)
        needsSystemEnablement.remove(id)
        try await loadInstalled(from: service)
    }

    private func verifying(_ id: String) { installStatus[id] = "Verifying…" }

    // Compare what agents can discover, including checkout grants and schema changes.
    private struct ToolSignature: Hashable {
        let name: String
        let description: String
        let schema: JSONValue
        let scope: String
    }
    @ObservationIgnored private var advertisedTools: [String: Set<ToolSignature>] = [:]
    @ObservationIgnored private var toolRequests: [String: UUID] = [:]

    func refreshToolAvailability(_ id: String, notify: Bool = true) async {
        guard installationWorkspace[id] == nil, !closing.contains(id) else { return }
        guard installed[id]?.manifest?.contributes.tools?.isEmpty == false,
              !needsSystemEnablement.contains(id), let root = activationRoot(id),
              let scope = authorizedRoots[id] else {
            recordTools([], for: id, scope: nil, notify: notify)
            return
        }
        let request = UUID()
        toolRequests[id] = request
        let available = await tools(in: root, only: id)
        guard toolRequests[id] == request else { return }
        recordTools(available, for: id, scope: scope, notify: notify)
    }

    func recordTools(_ tools: [IDETool], for id: String, scope: String?, notify: Bool = true) {
        toolRequests[id] = nil
        let current = Set(tools.map {
            ToolSignature(name: $0.name, description: $0.description, schema: $0.inputSchema, scope: scope ?? "")
        })
        guard current != advertisedTools[id, default: []] else { return }
        advertisedTools[id] = current.isEmpty ? nil : current
        guard notify else { return }
        toolRevision += 1
        for state in usageStates.allObjects { Task { await state.managedMCPToolsDidChange() } }
    }

    private func stopJobs(_ id: String) async throws {
        let active = jobs.values.filter { $0.extensionID == id }
        for job in active { job.cancel("Render stopped because the extension is being removed or disabled.") }
        for job in active { try await job.drain() }
    }

    func loadInstalledMetadata() async throws {
        let service = try await initialize()
        try await loadInstalled(from: service)
        for id in authorizedRoots.keys where installed[id] != nil && toolRequests[id] == nil && advertisedTools[id] == nil {
            await refreshToolAvailability(id, notify: false)
        }
    }

    func openScene(_ scene: String, item: InstalledExtensionMetadata, workspace: URL, state: AppState) async throws {
        guard item.verification != nil, let manifest = item.manifest, manifest.contributes.sceneIDs.contains(scene) else {
            throw UsageExtensionStatus.unavailable
        }
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        let id = manifest.id
        if let pending = sceneActivations[root]?[id] { return try await pending.value }
        let job = Task {
            let service = try await initialize()
            let verified = try await service.verifiedForActivation(id: id)
            guard verified.manifest.contributes.sceneIDs.contains(scene) else { throw UsageExtensionStatus.unavailable }
            if let panel = AgentExtensionRuntime.shared.panels.first(where: {
                $0.bundleIdentifier == item.bundleIdentifier && $0.workspace.path == root.path
            }) {
                try await panel.revalidate?()
                return
            }
            // The visible scene reviews high-risk permissions once it has connected.
            try await activate(verified, workspace: root, interactive: false, sceneState: state)
        }
        sceneActivations[root, default: [:]][id] = job
        defer {
            sceneActivations[root]?[id] = nil
            if sceneActivations[root]?.isEmpty == true { sceneActivations[root] = nil }
        }
        try await job.value
    }

    private func activateForInstall(_ release: InstalledRelease) async throws {
        if release.manifest.contributes.modelAdapters?.isEmpty == false {
            do {
                try await activate(release, workspace: AppSupport.bundleScopedURL, interactive: false, modelAdapterOnly: true)
            } catch ExtensionCatalogService.InstallError.disabled where needsSystemEnablement.contains(release.envelope.id) {
                // A verified adapter still needs the user's system approval.
            }
            return
        }
        guard let workspace = installationWorkspace[release.envelope.id] else { throw ExtensionCatalogService.InstallError.missingRelease }
        do {
            try await activate(release, workspace: workspace, interactive: !backgroundInstalls.contains(release.envelope.id))
        } catch ExtensionCatalogService.InstallError.disabled where needsSystemEnablement.contains(release.envelope.id) {
            // macOS registered the verified bundle. Leave it installed until the user enables it.
        }
    }

    private func activate(
        _ release: InstalledRelease, workspace: URL, interactive: Bool, sceneState: AppState? = nil, modelAdapterOnly: Bool = false
    ) async throws {
        guard let service else { throw ExtensionCatalogService.InstallError.missingRelease }
        let id = release.envelope.id
        if installStatus[id] != nil { installStatus[id] = "Activating…" }
        if workspace == Self.rendererRoot {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        }
        let checked = try await service.verifiedForActivation(id: id)
        guard checked.envelope == release.envelope else { throw ExtensionVerificationError.codeHashMismatch }
        let generation = try await sourceGeneration(release)
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let expectedHash = try checked.envelope.architectureHashes()[architecture]
        let state = modelAdapterOnly ? nil : sceneState ?? usageStates.allObjects.first { state in
            state.usageDashboard.integrations.contains { integration in
                release.manifest.contributes.usageProviders?.contains(where: { $0.pluginID == integration.pluginID }) == true &&
                    state.usageExtensionWorkspace(for: integration)?.standardizedFileURL.path == workspace.standardizedFileURL.path
            }
        } ?? appState
        try await AgentExtensionRuntime.shared.reload(workspace: workspace, bundleIdentifier: id + ".service",
            container: release.container, generation: generation, usesManifest: true, distributed: true,
            requiresDeveloperID: ExtensionTrust.developerIDSignedKeys.contains(release.envelope.keyId),
            reviewPermissions: interactive, appState: state, expectedCodeHash: expectedHash,
            modelAdapterOnly: modelAdapterOnly, revalidate: {
                let current = try await service.verifiedForActivation(id: id)
                guard current.envelope == checked.envelope else { throw ExtensionVerificationError.codeHashMismatch }
            }, requestEnablement: { _ in
                // Finish registration so Installed can show the extension while approval is pending.
                // The discovery monitor resumes tools and usage when macOS publishes the identity.
                self.needsSystemEnablement.insert(id)
                throw ExtensionCatalogService.InstallError.disabled
            })
        needsSystemEnablement.remove(id)
    }

    private func sourceGeneration(_ release: InstalledRelease) async throws -> String {
        try await Task.detached {
            let data = try Data(contentsOf: release.container.appending(path: "Contents/Info.plist"))
            guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let digest = info["RxCodeSourceDigest"] as? String else { throw ExtensionVerificationError.invalidPayload }
            return digest
        }.value
    }

    func refreshUsageForExtension(_ id: String) async {
        guard !needsSystemEnablement.contains(id),
              installed[id]?.manifest?.contributes.usageProviders?.isEmpty == false else { return }
        for state in usageStates.allObjects { await state.refreshUsageForExtension(id) }
    }

    func usageMetadata(_ pluginID: String) -> InstalledExtensionMetadata? {
        installed.values.first { item in
            item.manifest?.contributes.usageProviders?.contains { $0.pluginID == pluginID } == true
        }
    }

    func installedUsagePanel(pluginID: String, workspace: URL) -> ActivatedExtension? {
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        let panels = AgentExtensionRuntime.shared.panels.filter { $0.workspace == root }
        if let item = usageMetadata(pluginID), let id = item.manifest?.id {
            guard item.verification?.blocked == false, !disabledIDs.contains(id) else { return nil }
            return panels.first { $0.bundleIdentifier == item.bundleIdentifier }
        }
        // Reserved first-party IDs never select a development copy for a saved integration.
        guard !AppState.usagePluginIDs.contains(pluginID) else { return nil }
        let development = panels.filter { panel in
            panel.revalidate == nil && panel.manifest.contributes.usageProviders?.contains { $0.pluginID == pluginID } == true
        }
        return development.count == 1 ? development.first : nil
    }

    func seedUsage(_ pluginID: String, workspace: URL, explicit: Bool = false) async throws {
        let id = BundledUsageExtensions.releaseID(for: pluginID)
        guard explicit || !preparedSeeds.contains(id) else { return }
        let service = try await initialize()
        guard installationWorkspace[id] == nil else { throw ExtensionCatalogService.InstallError.busy }
        installationWorkspace[id] = workspace
        if !explicit { backgroundInstalls.insert(id) }
        defer {
            installationWorkspace[id] = nil
            finishBackgroundInstall(id)
        }
        if let root = Bundle.main.resourceURL {
            let resources = BundledUsageExtensions(directory: root.appending(path: "BundledExtensions"))
            do { _ = try await service.seedUsageProvider(pluginID, from: resources, explicit: explicit) }
            catch ExtensionVerificationError.revoked where !explicit {
                // Keep any newer installed replacement and allow catalog recovery of a revoked seed.
                logger.notice("Bundled usage extension is revoked: \(id, privacy: .public)")
            }
        }
        try await loadInstalled(from: service)
        preparedSeeds.insert(id)
    }

    func usagePanel(pluginID: String, workspace: URL) async throws -> ActivatedExtension {
        if let panel = installedUsagePanel(pluginID: pluginID, workspace: workspace),
           panel.revalidate == nil || preparedSeeds.contains(panel.manifest.id) { return panel }
        if let job = usageActivations[workspace]?[pluginID] { try await job.value }
        else {
            let job = Task {
                try await seedUsage(pluginID, workspace: workspace)
                guard let item = usageMetadata(pluginID), let id = item.manifest?.id else { throw UsageExtensionStatus.install }
                if item.verification?.blocked == true { throw UsageExtensionStatus.blocked }
                if disabledIDs.contains(id) { throw UsageExtensionStatus.enable }
                guard installedUsagePanel(pluginID: pluginID, workspace: workspace) == nil else { return }
                let service = try await initialize()
                let release = try await service.verifiedForActivation(id: id)
                try await activate(release, workspace: workspace, interactive: false)
            }
            usageActivations[workspace, default: [:]][pluginID] = job
            defer {
                usageActivations[workspace]?[pluginID] = nil
                if usageActivations[workspace]?.isEmpty == true { usageActivations[workspace] = nil }
            }
            try await job.value
        }
        guard let panel = installedUsagePanel(pluginID: pluginID, workspace: workspace) else { throw UsageExtensionStatus.unavailable }
        return panel
    }
}

extension ExtensionCatalogController {
    func modelAdapter(
        for request: ModelAdapterRequest, bundledPluginID: String
    ) async throws -> (response: ModelAdapterResponse, release: String) {
        guard ExtensionPluginAPI.v2Enabled else { throw ModelAdapterActivationError.featureDisabled }
        #if !DEBUG
        guard ExtensionProductionTrust.bundled?.appleSigning == .developerID else {
            throw ModelAdapterActivationError.unverified
        }
        #endif
        let service = try await initialize()
        let bundledID = BundledUsageExtensions.releaseID(for: bundledPluginID)
        try await prepareBundledModelAdapter(bundledPluginID, id: bundledID, service: service)

        try await loadInstalled(from: service)
        let matches: [(id: String, rank: Int, enabled: Bool)] = installed.values.compactMap { item in
            guard let manifest = item.manifest,
                  let rank = manifest.contributes.modelAdapters?.compactMap({ $0.specificity(for: request) }).max() else { return nil }
            return (manifest.id, rank, !disabledIDs.contains(manifest.id) && item.verification?.blocked != true)
        }
        let enabled = matches.filter(\.enabled)
        let candidates = enabled.isEmpty ? matches : enabled
        guard let highest = candidates.map(\.rank).max() else {
            if try await service.isDisabled(id: bundledID) { throw ModelAdapterActivationError.disabled }
            if installed[bundledID] != nil { throw ModelAdapterActivationError.incompatible }
            throw ModelAdapterActivationError.missing
        }
        let winners = candidates.filter { $0.rank == highest }.map(\.id).sorted()
        guard winners.count == 1, let id = winners.first else { throw ModelAdapterActivationError.tied(winners) }

        do {
            let release = try await service.verifiedForActivation(id: id)
            let generation = try await sourceGeneration(release)
            let root = AppSupport.bundleScopedURL
            let bundleID = id + ".service"
            if !AgentExtensionRuntime.shared.hasModelAdapter(workspace: root, bundleIdentifier: bundleID, generation: generation) {
                if let task = adapterActivations[id] {
                    try await task.value
                } else {
                    let task = Task { try await activate(release, workspace: root, interactive: false, modelAdapterOnly: true) }
                    adapterActivations[id] = task
                    defer { adapterActivations[id] = nil }
                    try await task.value
                }
            }
            try Task.checkCancellation()
            let rules = try await AgentExtensionRuntime.shared.resolveModelAdapter(request, workspace: root,
                                                                                  bundleIdentifier: bundleID, generation: generation)
            let current = try await service.verifiedForActivation(id: id)
            guard current.envelope == release.envelope else { throw ModelAdapterActivationError.incompatible }
            return (rules, "\(id)@\(release.envelope.version):\(generation)")
        } catch ExtensionVerificationError.revoked {
            throw ModelAdapterActivationError.revoked
        } catch ExtensionCatalogService.InstallError.disabled {
            throw needsSystemEnablement.contains(id) ? ModelAdapterActivationError.systemApproval : ModelAdapterActivationError.disabled
        } catch ExtensionCallError.timeout {
            throw ModelAdapterActivationError.timedOut
        } catch ExtensionCallError.extensionBlocked {
            throw ModelAdapterActivationError.systemApproval
        } catch ExtensionCallError.invalidRequest {
            throw ModelAdapterActivationError.incompatible
        }
    }

    private func prepareBundledModelAdapter(_ pluginID: String, id: String, service: ExtensionCatalogService) async throws {
        guard !preparedSeeds.contains(id), let root = Bundle.main.resourceURL else { return }
        if let task = adapterSeeds[id] {
            try await task.value
            return
        }
        let task = Task {
            let resources = BundledUsageExtensions(directory: root.appending(path: "BundledExtensions"))
            do {
                _ = try await service.seedUsageProvider(pluginID, from: resources)
            } catch ExtensionVerificationError.revoked {
                guard (try? await service.verifiedForActivation(id: id)) != nil else {
                    throw ModelAdapterActivationError.revoked
                }
            }
            preparedSeeds.insert(id)
        }
        adapterSeeds[id] = task
        defer { adapterSeeds[id] = nil }
        try await task.value
    }
}

enum ModelAdapterActivationError: LocalizedError {
    case featureDisabled, unverified, missing, incompatible, disabled, systemApproval, revoked, timedOut
    case tied([String])

    var errorDescription: String? {
        switch self {
        case .featureDisabled: "Enable the Extension API in this test build, then reopen Video Studio."
        case .unverified: "This app has no Developer ID adapter signing trust configured. Install a signed RxCode build with the production trust keys."
        case .missing: "Install the signed video model adapter from Settings → Extensions, then generate again."
        case .incompatible: "Update the model adapter from Settings → Extensions to a version compatible with this checkpoint and engine."
        case .disabled: "Enable the model adapter in Settings → Extensions, then generate again."
        case .systemApproval: "In RxCode Settings → Extensions → Installed, select Review Access for the model adapter, approve it, then generate again."
        case .revoked: "Install an updated model adapter from Settings → Extensions. The current signature has been revoked."
        case .timedOut: "The model adapter timed out. Check that it is enabled in Settings → Extensions, then try again."
        case .tied(let ids): "Multiple model adapters match this checkpoint. Disable the duplicate in Settings → Extensions: \(ids.joined(separator: ", "))."
        }
    }
}

extension ExtensionCatalogController {
    private func permitted(_ id: String, root: URL) -> Bool {
        (coversAllProjects(id) || authorizedRoots[id] == root.path) && !closing.contains(id) && !pendingRemovals.contains(id)
            && !disabledIDs.contains(id) && installationWorkspace[id] == nil
            && installed[id]?.verification?.blocked == false
    }

    private func activePanel(_ id: String, root: URL) -> ActivatedExtension? {
        guard permitted(id, root: root) else { return nil }
        return AgentExtensionRuntime.shared.panels.first {
            $0.manifest.id == id && $0.workspace.path == root.path && $0.revalidate != nil
        }
    }

    func ready(_ id: String) -> Bool {
        guard let root = activationRoot(id), let panel = activePanel(id, root: root.standardizedFileURL.resolvingSymlinksInPath()),
              panel.manifest.contributes.tools?.isEmpty == false else { return false }
        return panel.manifest.effectivePermissions.filter { $0.risk == .high }.allSatisfy {
            ExtensionPermissionStore.shared.decision(for: $0, identity: id) == .confirm
        }
    }

    func tools(in workspace: URL, only extensionID: String? = nil) async -> [IDETool] {
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        var result: [IDETool] = []
        for (id, item) in installed where (extensionID == nil || extensionID == id) && permitted(id, root: root) {
            guard let tools = item.manifest?.contributes.tools, !tools.isEmpty, let service else { continue }
            do {
                if activePanel(id, root: root) == nil {
                    let release = try await service.verifiedForActivation(id: id)
                    try await activate(release, workspace: root, interactive: false)
                }
                guard let panel = activePanel(id, root: root) else { continue }
                try await panel.revalidate?()
                for tool in tools {
                    try await panel.broker.authorizeTool(tool, workspace: root)
                    let schema = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tool.inputSchema))
                    if permitted(id, root: root) {
                        result.append(IDETool(name: tool.qualifiedName(extensionID: id), description: tool.description,
                                              visibility: .alwaysIDEOnly, inputSchema: schema))
                    }
                }
            } catch { logger.debug("Extension tool unavailable: \(error.localizedDescription, privacy: .public)") }
        }
        return result
    }

    func callTool(_ name: String, arguments: JSONValue, workspace: URL, session: String,
                  current: @escaping () -> Bool) async throws -> JSONValue {
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        guard let (id, item) = installed.first(where: { id, item in
            item.manifest?.contributes.tools?.contains { $0.qualifiedName(extensionID: id) == name } == true
        }), let panel = activePanel(id, root: root), let container = item.containerURL,
            let tool = panel.manifest.contributes.tools?.first(where: { $0.qualifiedName(extensionID: id) == name }),
            tool.isValid(extensionID: id) else { throw IDEToolError.notSupported("Extension unavailable in this checkout.") }
        guard let values = try? JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(arguments)),
              tool.accepts(values) else {
            throw IDEToolError.invalidArguments("Pass exactly the required, nonempty string arguments.")
        }
        let valid = { current() && self.activePanel(id, root: root)?.broker === panel.broker }
        let verify = {
            try await panel.revalidate?()
            do { try await panel.broker.authorizeTool(tool, workspace: root) }
            catch {
                throw IDEToolError.notSupported("Review this extension’s access in Settings → Extensions → Installed → Permissions.")
            }
        }
        try await verify()
        guard valid(), jobs[session]?.running != true else { throw IDEToolError.notSupported("Render unavailable or already running.") }
        if tool.handler == "service" {
            let input = ExtensionToolInvocation(name: tool.name, arguments: values)
            let text = try await AgentExtensionRuntime.shared.invokeTool(input, panel: panel)
            try await verify()
            guard valid() else { throw ExtensionCallError.extensionBlocked }
            return .string(text)
        }
        guard let entry = values["entry"], let composition = values["composition"], !composition.hasPrefix("-"),
              !entry.hasPrefix("-"), let output = values["output"] else {
            throw IDEToolError.invalidArguments("Pass entry, composition and output as nonempty strings.")
        }
        let job = ExtensionRenderJob(extensionID: id, session: session, composition: composition)
        jobs[session] = job
        let bin = container.appending(path: "Contents/Extensions/Service.appex/Contents/Resources/Renderer").resolvingSymlinksInPath()
        let file = try await withTaskCancellationHandler {
            try await job.run(root: root, bin: bin, entry: entry, output: output, current: valid, verify: verify)
        } onCancel: { Task { @MainActor in job.cancel() } }
        return .object(["file": .string(file.path), "type": .string("video/mp4")])
    }
}

extension CatalogExtensionRelease {
    var publisherText: String {
        signatureVerification?.publisher ?? keyId
    }

    var compatibilityText: String {
        let cpu = manifest?.architectures == ["arm64"] ? "Apple Silicon" : "Apple Silicon and Intel"
        return "macOS 26+ · \(cpu) · API \(pluginApi)"
    }

    var accessText: String {
        manifest?.effectivePermissions.map(\.id.rawValue).joined(separator: " · ") ?? "Review access during installation"
    }
}

extension ExtensionCatalogController {
    func toolStatus(_ id: String) -> String? {
        if pendingRemovals.contains(id) { return "Uninstall incomplete" }
        guard installed[id]?.manifest?.contributes.tools?.isEmpty == false else { return nil }
        if disabledIDs.contains(id) { return "Disabled" }
        if needsSystemEnablement.contains(id) { return "Awaiting macOS enablement" }
        return ready(id) ? (coversAllProjects(id) ? "Ready in all projects" : "Ready") : "Activation or permission required"
    }

    func dismissJob(_ session: String) {
        guard jobs[session]?.running == false else { return }
        jobs[session] = nil
    }
}
