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
        case .unverified: "This app has no Developer ID adapter signing trust configured. Install a signed Flowcy build with the production trust keys."
        case .missing: "Install the signed video model adapter from Settings → Extensions, then generate again."
        case .incompatible: "Update the model adapter from Settings → Extensions to a version compatible with this checkpoint and engine."
        case .disabled: "Enable the model adapter in Settings → Extensions, then generate again."
        case .systemApproval: "In Flowcy Settings → Extensions → Installed, select Review Access for the model adapter, approve it, then generate again."
        case .revoked: "Install an updated model adapter from Settings → Extensions. The current signature has been revoked."
        case .timedOut: "The model adapter timed out. Check that it is enabled in Settings → Extensions, then try again."
        case .tied(let ids): "Multiple model adapters match this checkpoint. Disable the duplicate in Settings → Extensions: \(ids.joined(separator: ", "))."
        }
    }
}

extension ExtensionCatalogController {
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
        registerJob(job, for: session)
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
        return "macOS \(manifest?.minimumMacOSVersion ?? "26")+ · \(cpu) · API \(pluginApi)"
    }

    var accessText: String {
        manifest?.effectivePermissions.map(\.id.rawValue).joined(separator: " · ") ?? "Review access during installation"
    }
}
