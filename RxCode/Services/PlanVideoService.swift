import RxCodeExtensionDistribution
import RxAuthSwift
import AVFoundation
import Foundation
import Observation
import RxCodeCore
import RxCodeExtensionSDK
import RxCodeExtensionBuild

extension AppState {
    var videoSections: [AgentModelSection] {
        guard isSignedIn else { return [] }
        return availableAgentModelSections(includeFlowcy: true).compactMap { section in
            let models = section.models.filter { model in
                switch model.provider {
                case .flowcy: return flowcyModelAccountID == rxUser?.id && model.id != AgentModel.flowcyDefaultID
                case .localAgent:
                    guard let local = localModels.installed.first(where: { $0.id == model.id }) else { return false }
                    return local.studioKind == .chat && localModels.runtime(for: local.format) != nil
                default: return false
                }
            }
            guard !models.isEmpty else { return nil }
            return AgentModelSection(id: section.id, title: section.provider == .localAgent ? "On this Mac" : section.title,
                                     provider: section.provider, models: models)
        }
    }
    var videoModels: [AgentModel] { videoSections.flatMap(\.models) }

    func videoSelection(_ model: AgentModel) -> PlanAgentSelection {
        let local = localModels.installed.first(where: { $0.id == model.id })
        let runtime = model.provider == .localAgent ? local?.format.rawValue ?? "unavailable" : "flowcy-cloud"
        return PlanAgentSelection(agentID: model.provider.rawValue, providerID: model.provider.rawValue,
                                  modelID: model.id, runtimeID: runtime)
    }

    var videoAgents: [PlanAgent] {
        availableAgentModelSections(includeFlowcy: true).flatMap { section in
            section.models.map { model in
                let available = videoModels.contains(model)
                return PlanAgent(selection: available ? videoSelection(model) : PlanAgentSelection(
                    agentID: section.id, providerID: model.provider.rawValue, modelID: model.id, runtimeID: section.id
                ), name: model.displayName, thinkingLevels: [],
                unavailableReason: available ? nil : "This runtime cannot guarantee isolated video direction.")
            }
        }
    }
}

@MainActor enum VideoExtension {
    static let id = ExtensionManifest.flowcyCutID
    static var item: InstalledExtensionMetadata? { ExtensionCatalogController.shared.installed[id] }
    static var enabled: Bool {
        let catalog = ExtensionCatalogController.shared
        return item?.verification?.blocked == false && item?.manifest?.isCompatible == true &&
            item?.manifest?.contributes.planSections?.first?.id == "plan-video" &&
            !catalog.disabledIDs.contains(id) && !catalog.pendingRemovals.contains(id) &&
            !catalog.needsSystemEnablement.contains(id) && catalog.installStatus[id] == nil
    }
    static var permitted: Bool {
        guard enabled, let manifest = item?.manifest else { return false }
        return manifest.permissions.filter { $0.risk == .high }.allSatisfy {
            ExtensionPermissionStore.shared.decision(for: $0, identity: id) == .confirm
        }
    }
    static var resources: URL? { item?.containerURL?.appending(path: "Contents/Extensions/Service.appex/Contents/Resources") }

    static func verify(_ hash: String) async throws -> InstalledRelease {
        try Task.checkCancellation()
        guard permitted, let service = ExtensionCatalogController.shared.service else {
            throw PlanVideoFailure("Enable FlowcyCut and grant Plan Video permissions in Settings.")
        }
        let release = try await service.verifiedForActivation(id: id)
        guard permitted, release.envelope.sha256 == hash, item?.verification?.sha256 == hash else {
            throw PlanVideoFailure("FlowcyCut changed. Review the updated extension before continuing.")
        }
        return release
    }

    static func invoke(_ action: String, capability: UUID, scene: Int? = nil) async throws -> PlanReply {
        guard let hash = item?.verification?.sha256 else { throw ExtensionCallError.extensionBlocked }
        let release = try await verify(hash)
        let catalog = ExtensionCatalogController.shared
        let runtime = AgentExtensionRuntime.shared
        let generation = try await catalog.sourceGeneration(release)
        func panel() -> ActivatedExtension? {
            runtime.panels.first { $0.permissionIdentity == id && $0.generation == generation && $0.revalidate != nil }
        }
        if panel() == nil {
            try await catalog.activate(release, workspace: ExtensionCatalogController.rendererRoot, interactive: false)
        }
        guard let active = panel() else { throw ExtensionCallError.extensionBlocked }
        var arguments = ["id": capability.uuidString]
        if let scene { arguments["scene"] = String(scene) }
        let value = try await runtime.invokeTool(.init(name: "planVideo." + action, arguments: arguments), panel: active)
        return try JSONDecoder().decode(PlanReply.self, from: Data(value.utf8))
    }
}

/// Scoped to the authenticated host. No generic URL, header or token is exposed to the contributor.
@MainActor struct PlanSpeech {
    let state: AppState
    let account: String
    let session: UUID

    private func check() throws {
        try Task.checkCancellation()
        guard VideoExtension.permitted, state.isSignedIn, state.rxUser?.id == account,
              state.rxAuth.planSession == session else { throw CancellationError() }
    }
    private func send(body: Data? = nil, key: UUID? = nil, catalog: Bool = false) async throws -> Data {
        try check()
        guard let token = await state.rxAuth.accessToken(forceRefresh: false) else {
            throw PlanVideoFailure("Sign in with Flowcy to continue.")
        }
        try check()
        let path = catalog ? "models?capability=speech" : (body == nil ? "ai/voices?provider=azure" : "ai/speech")
        var request = URLRequest(url: URL(string: "https://flowcy.dev/api/v1/" + path)!, timeoutInterval: 305)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let body, let key {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("speech:azure:" + key.uuidString, forHTTPHeaderField: "Idempotency-Key")
            request.httpBody = body
        }
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        try check()
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data
        case 401: throw PlanVideoFailure("Sign in with Flowcy to continue.")
        case 402, 429: throw PlanVideoFailure("Flowcy usage limit reached. Check your allowance.")
        default: throw PlanVideoFailure("Flowcy speech is unavailable.")
        }
    }

    func model(voice: String) async throws -> PlanSpeechResponse.Model {
        try PlanSpeechResponse.model(await send(catalog: true), voice: voice)
    }

    func voices() async throws -> [String] {
        struct Voice: Decodable { let ShortName: String }
        return try JSONDecoder().decode([Voice].self, from: await send()).map(\.ShortName)
    }
    func generate(_ text: String, settings: PlanVideoSettings, key: UUID) async throws -> Data {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        guard settings.voice.range(of: #"^[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil,
              PlanVideoSettings.voices[settings.language] != nil, settings.voice.hasPrefix(settings.language + "-")
        else { throw PlanVideoFailure("Select a supported language and voice.") }
        let ssml = "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='\(settings.language)'><voice name='\(settings.voice)'>\(escaped)</voice></speak>"
        let body = try JSONEncoder().encode(["provider": "azure", "format": "audio-24khz-48kbitrate-mono-mp3", "ssml": ssml])
        return try PlanSpeechResponse.audio(await send(body: body, key: key))
    }
}

/// Host-owned interactions outlive a single XPC reply. Only an installed,
/// verified plan provider can redeem a capability issued by a visible card.
@MainActor @Observable final class VideoHub {
    static let shared = VideoHub()
    private(set) var jobs: [UUID: VideoTask] = [:]
    private var pickers: [UUID: UUID] = [:]
    private var replies: [UUID: PlanReply] = [:]
    private var pending: [UUID: VideoTask] = [:]
    private var voices: [String: [String]] = [:]

    func openPicker(_ section: UUID) async throws -> UUID {
        let token = UUID()
        pickers[section] = token
        do {
            guard case .pending(let id) = try await VideoExtension.invoke("pick", capability: section),
                  pickers[section] == id else { throw CancellationError() }
            return id
        } catch {
            if pickers[section] == token { pickers[section] = nil }
            throw error
        }
    }

    func finishPicker(_ section: UUID, token: UUID, selection: PlanAgentSelection?) async throws -> PlanAgentSelection? {
        guard pickers[section] == token else { throw CancellationError() }
        pickers[section] = nil
        replies[token] = .selected(selection)
        defer { replies[token] = nil }
        guard case .selected(let result) = try await VideoExtension.invoke("selected", capability: token),
              result == selection else { throw CancellationError() }
        return result
    }

    func close(_ section: UUID) {
        if let token = pickers.removeValue(forKey: section) { replies[token] = nil }
    }

    func start(_ task: VideoTask) async throws {
        let plan = task.approval.plan
        guard jobs[plan]?.running != true else { return }
        jobs[plan] = task
        pending[task.approval.id] = task
        defer { pending[task.approval.id] = nil }
        do {
            guard case .pending(let id) = try await VideoExtension.invoke("start", capability: task.approval.id),
                  id == task.approval.id else { throw ExtensionCallError.invalidRequest }
        } catch {
            if !task.started { jobs[plan] = nil; throw error }
        }
    }

    func handle(_ request: PlanRequest, state: AppState) throws -> PlanReply {
        guard VideoExtension.permitted, state.isSignedIn, let account = state.rxUser?.id else {
            throw ExtensionCallError.permissionDenied
        }
        switch request {
        case .discover: return .agents(state.videoAgents)
        case .voices(let language): return .voices((voices[account] ?? []).filter { $0.hasPrefix(language + "-") })
        case .showPicker(let section):
            if let token = pickers[section] { return .pending(token) }
        case .selection(let token):
            if let reply = replies.removeValue(forKey: token) { return reply }
        case .start(let approval):
            if let task = pending.removeValue(forKey: approval), task.state === state, task.isCurrent {
                task.start()
                return .pending(approval)
            }
        case .speech(let id, let scene):
            if let task = jobs.values.first(where: { $0.approval.id == id && $0.state === state && $0.isCurrent }),
               task.consumeSpeech(scene) { return .pending(id) }
        case .status(let id), .cancel(let id), .resume(let id), .result(let id):
            if let task = jobs.values.first(where: { $0.approval.id == id && $0.state === state && $0.isCurrent }) {
                if case .cancel = request { task.cancel() }
                if case .result = request, task.completed { return .artifact(id) }
                return .status(task.activity, task.progress)
            }
        }
        throw ExtensionCallError.permissionDenied
    }

    func invalidate() {
        pickers.removeAll()
        replies.removeAll()
        pending.removeAll()
        voices.removeAll()
        for job in jobs.values where job.running { job.cancel() }
    }

    func remember(_ values: [String], account: String) { voices = [account: values] }
}
