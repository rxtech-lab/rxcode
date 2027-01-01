import AppKit
import AVKit
import RxCodeCore
import RxCodeExtensionBuild
import RxCodeExtensionDistribution
import RxCodeExtensionSDK
import SwiftUI

/// A separate launch path for the clean release runner. No WorkspaceManager,
/// auth manager or network provider is constructed in either process.
@MainActor final class PlanVideoAcceptance {
    private typealias Approval = PlanVideoLedger.Approval
    private let runtime = AgentExtensionRuntime()
    private let section = UUID()
    private let interaction = UUID()
    private var selection: PlanAgentSelection?
    private var pending: PlanRequest?
    private var response: PlanReply?
    private var window: NSWindow?
    private let id = ExtensionManifest.flowcyCutID
    private let root: URL
    private let package: URL
    private let envelope: ExtensionReleaseEnvelope
    private let installer: ExtensionCatalogService

    private struct Offline: ExtensionCatalog {
        func releases() async throws -> [CatalogExtensionRelease] { throw URLError(.notConnectedToInternet) }
        func download(_ release: CatalogExtensionRelease, to file: URL) async throws { throw URLError(.notConnectedToInternet) }
        func revocations() async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
    }

    static func launch() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task {
            do {
                let args = CommandLine.arguments
                guard args.count == 5, ["prepare", "resume"].contains(args[2]),
                      let nonce = UUID(uuidString: args[4]) else { throw PlanVideoFailure("Invalid acceptance invocation.") }
                let run = try PlanVideoAcceptance(package: URL(filePath: args[3]), nonce: nonce, prepare: args[2] == "prepare")
                try await run.execute(prepare: args[2] == "prepare")
                exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data(("FlowcyCut acceptance failed: " + error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
        }
        app.run()
        exit(EXIT_FAILURE)
    }

    private init(package: URL, nonce: UUID, prepare: Bool) throws {
        guard let pins = ExtensionProductionTrust.bundled, pins.appleSigning == .developerID,
              let key = pins.flowcyCut else { throw PlanVideoFailure("Missing production FlowcyCut key.") }
        self.package = package
        let release = try JSONDecoder().decode(ExtensionReleaseEnvelope.self, from: Data(contentsOf: package.appending(path: "signature.json")))
        guard release.id == ExtensionManifest.flowcyCutID, release.keyId == key,
              release.pluginApi == "2.1" else { throw ExtensionVerificationError.invalidPayload }
        try release.verifySignature(keys: pins.keys)
        envelope = release
        let directory = FileManager.default.temporaryDirectory.appending(component: "RxCodeAcceptance-" + nonce.uuidString)
        if prepare {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw ExtensionVerificationError.invalidPayload
        }
        root = directory
        let store = try ExtensionRevocationStore(file: directory.appending(path: "policy"), publicKey: pins.revocationKey)
        installer = ExtensionCatalogService(support: directory, keys: pins.keys, revocations: store,
            catalog: Offline(), developerIDSignedKeys: [key], activate: { _ in }, deactivate: { item in
                try AgentExtensionDevelopment.unregister(item.container)
            }, blocked: { _ in })
    }

    private func verify() async throws -> InstalledRelease {
        let item = try await installer.verifiedForActivation(id: id)
        guard item.envelope == envelope else { throw ExtensionVerificationError.digestMismatch }
        return item
    }

    private func execute(prepare: Bool) async throws {
        if let baseline = Bundle.main.url(forResource: "revocations", withExtension: "json", subdirectory: "BundledExtensions") {
            let signature = try String(contentsOf: baseline.appendingPathExtension("sig"), encoding: .utf8)
            try await installer.seedBaseline(data: Data(contentsOf: baseline), signature: signature.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let checkpoint = root.appending(path: "checkpoint.json")
        if prepare {
            try await installer.install(package.appending(path: "FlowcyCut.zip"), envelope: envelope, source: .flowcy, explicit: true)
            let item = try await verify()
            try await activate(item)
            let choice = try await pick()
            var settings = PlanVideoSettings()
            settings.selection = choice
            let approval = Approval(plan: section, revision: UUID(), settings: settings, account: "offline",
                session: UUID(), source: "~~~plan-video\nExplain the account boundary.\n~~~", instructions: "Two scenes")
            let job = try PlanVideoLedger(root: root.appending(path: "PlanVideos"), approval: approval)
            try await exerciseInterruptions(settings)
            try await call("start", approval.id, expect: .start(approval.id), answer: .pending(approval.id))
            let scenes = try Data(contentsOf: package.appending(path: "scenes.json"))
            let result = try await job.perform(index: 0, speech: false, input: Data(approval.source.utf8), authorize: { _ = try await self.verify() }) { _ in
                try await Task.sleep(for: .seconds(13))
                return scenes
            }
            _ = try PlanVideoDocument.checked(result)
            try result.write(to: job.folder.appending(path: "scenes.json"), options: .atomic)
            let panel = try panel()
            runtime.closeSessions(bundleIdentifier: panel.bundleIdentifier)
            do {
                _ = try await runtime.invokeTool(.init(name: "planVideo.status", arguments: ["id": approval.id.uuidString]), panel: panel)
                throw PlanVideoFailure("A disconnected panel accepted work.")
            } catch ExtensionCallError.extensionBlocked {}
            try JSONEncoder().encode(approval).write(to: checkpoint, options: .atomic)
        } else {
            let item = try await verify()
            try await activate(item)
            let approval = try JSONDecoder().decode(Approval.self, from: Data(contentsOf: checkpoint))
            guard approval.account == PlanVideoLedger.digest(Data("offline".utf8)), approval.provider == id,
                  approval.section == "plan-video", approval.settings.selection?.modelID == "offline-director",
                  PlanVisualBlock.first(.planVideo, in: approval.source) != nil else { throw ExtensionCallError.invalidRequest }
            let job = try PlanVideoLedger(root: root.appending(path: "PlanVideos"), approval: approval)
            let bytes = try await job.perform(index: 0, speech: false, input: Data(approval.source.utf8), authorize: { _ = try await self.verify() }) { _ in
                throw PlanVideoFailure("Restart repeated the direction request.")
            }
            let planRoot = root.appending(path: "PlanVideos/" + approval.plan.uuidString)
            let pending = PlanVideoCard.Take.list(root: planRoot, account: "offline")
            guard let saved = pending.first(where: { $0.id == approval.id }), saved.movie == nil,
                  saved.approval.revision == approval.revision, saved.approval.fingerprint == approval.fingerprint, saved.sceneDigest == PlanVideoLedger.digest(bytes),
                  let scenes = saved.scenes, PlanVideoCard.Take.list(root: planRoot, account: "other").isEmpty else {
                throw PlanVideoFailure("The original section did not recover its private scenes.")
            }
            let movie = try await render(job, document: scenes, item: item)
            guard PlanVideoCard.Take.list(root: planRoot, account: "offline")
                .contains(where: { $0.id == approval.id && $0.approval.revision == approval.revision && $0.movie == movie }) else {
                throw PlanVideoFailure("The original section did not receive its attachment.")
            }
            try await playback(movie)
            runtime.closeSessions(bundleIdentifier: id + ".service")
            try await installer.uninstall(id: id)
            guard PlanVideoCard.Take.list(root: planRoot, account: nil).contains(where: {
                $0.id == approval.id && $0.movie == movie && $0.scenes == nil
            }), try await AVURLAsset(url: movie).load(.isPlayable) else { throw PlanVideoFailure("Lost attachment.") }
            let report: [String: Any] = ["sha256": envelope.sha256, "productionVerification": true, "installed": true,
                "nativePicker": true, "attached": true, "playable": true, "cancelled": true, "restart": true,
                "accountChange": true, "disconnect": true]
            let data = try JSONSerialization.data(withJSONObject: report)
            FileHandle.standardOutput.write(Data("FLOWCYCUT_REPORT ".utf8) + data + Data([10]))
        }
    }

    private func activate(_ item: InstalledRelease) async throws {
        let workspace = root.appending(path: "EmptyWorkspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let generation = try await ExtensionCatalogController.shared.sourceGeneration(item)
        let hash = try envelope.architectureHashes()["arm64"]
        try await runtime.reload(workspace: workspace, bundleIdentifier: id + ".service", container: item.container,
            generation: generation, usesManifest: true, distributed: true, requiresDeveloperID: true,
            reviewPermissions: false, expectedCodeHash: hash, acceptance: self, revalidate: { _ = try await self.verify() }) { enabled in
                self.show(SystemExtensionBrowser())
                for _ in 0..<120 {
                    if enabled() { return }
                    try await Task.sleep(for: .seconds(1))
                }
                throw PlanVideoFailure("macOS approval timed out.")
            }
    }

    private func panel() throws -> ActivatedExtension {
        guard let panel = runtime.panels.first(where: { $0.permissionIdentity == id && $0.requiresDeveloperID }) else {
            throw ExtensionCallError.extensionBlocked
        }
        return panel
    }

    // Redeem only the one capability currently being checked by this process.
    func reply(_ request: PlanRequest) throws -> PlanReply {
        guard let expected = pending, let response else { throw ExtensionCallError.permissionDenied }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard try encoder.encode(request) == encoder.encode(expected) else { throw ExtensionCallError.permissionDenied }
        pending = nil
        return response
    }

    private func call(_ name: String, _ token: UUID, scene: Int? = nil, expect: PlanRequest, answer: PlanReply) async throws {
        _ = try await verify()
        var arguments = ["id": token.uuidString]
        if let scene { arguments["scene"] = String(scene) }
        pending = expect
        response = answer
        defer { pending = nil; response = nil }
        let text = try await runtime.invokeTool(.init(name: "planVideo." + name, arguments: arguments), panel: panel())
        let received = try JSONDecoder().decode(PlanReply.self, from: Data(text.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard pending == nil, try encoder.encode(answer) == encoder.encode(received) else { throw ExtensionCallError.invalidRequest }
    }

    private func show<V: View>(_ view: V) {
        let host = window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        window = host
        host.title = "Plan Video · Offline acceptance"
        host.contentView = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity))
        host.center()
        host.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func pick() async throws -> PlanAgentSelection {
        try await call("pick", section, expect: .showPicker(section), answer: .pending(interaction))
        let model = AgentModel(provider: .localAgent, id: "offline-director", displayName: "Offline Director")
        let group = AgentModelSection(id: "offline", title: "On this Mac", provider: .localAgent, models: [model])
        show(ComposerModelList(sections: [group], remote: nil, refreshing: false, selectedKey: "", goBack: nil) { chosen in
            self.selection = PlanAgentSelection(agentID: "offline", providerID: chosen.provider.rawValue,
                modelID: chosen.id, runtimeID: "offline")
        })
        try await Task.sleep(for: .seconds(31))
        // Target the picker directly. A CI process launched from the shell
        // may have a first responder without being the frontmost application.
        guard let window, window.isVisible, window.firstResponder != nil, let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else {
            throw PlanVideoFailure("The model picker did not open.")
        }
        window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(250))
        guard let selection, selection.modelID == model.id else { throw PlanVideoFailure("The native picker did not select the fixture model.") }
        try await call("selected", interaction, expect: .selection(interaction), answer: .selected(selection))
        return selection
    }

    private actor Account {
        var valid = true
        func invalidate() { valid = false }
        func check() throws { if !valid { throw CancellationError() } }
    }

    private func exerciseInterruptions(_ settings: PlanVideoSettings) async throws {
        for cancel in [true, false] {
            let approval = Approval(plan: section, revision: UUID(), settings: settings, account: "offline",
                session: UUID(), source: "Offline interruption", instructions: "")
            let job = try PlanVideoLedger(root: root.appending(path: "PlanVideos"), approval: approval)
            let account = Account()
            let (submitted, continuation) = AsyncStream<Void>.makeStream()
            let operation = Task {
                defer { continuation.finish() }
                return try await job.perform(index: 0, speech: true, input: Data(), authorize: { try await account.check() }) { _ in
                    continuation.yield(())
                    if cancel { try await Task.sleep(for: .seconds(20)) }
                    else { await account.invalidate() }
                    return Data([1])
                }
            }
            for await _ in submitted { break }
            if cancel { operation.cancel() }
            do {
                _ = try await operation.value
                throw ExtensionCallError.invalidRequest
            } catch let error as PlanVideoFailure where error.message.hasPrefix(PlanVideoLedger.unknown) {}
            guard !FileManager.default.fileExists(atPath: job.folder.appending(path: "speech-0.data").path) else {
                throw PlanVideoFailure("An invalidated session kept a delayed response.")
            }
        }
    }

    private func render(_ job: PlanVideoLedger, document: PlanVideoDocument, item: InstalledRelease) async throws -> URL {
        let approval = job.approval
        guard document.scenes.count == 2 else { throw ExtensionCallError.invalidRequest }
        let project = job.folder.appending(path: "render")
        let media = project.appending(path: "public")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        var frames: [Int] = []
        for (i, scene) in document.scenes.enumerated() {
            try await call("speech", approval.id, scene: i, expect: .speech(approval.id, i), answer: .pending(approval.id))
            let source = package.appending(path: "fixture-\(i).mp3")
            let audio = try await job.perform(index: i, speech: true, input: Data(scene.narration.utf8),
                authorize: { _ = try await self.verify() }) { _ in
                if i == 0 { try await Task.sleep(for: .seconds(13)) }
                return try Data(contentsOf: source)
            }
            let file = media.appending(path: "scene-\(i).mp3")
            try audio.write(to: file, options: .atomic)
            let seconds = try await AVURLAsset(url: file).load(.duration).seconds
            guard seconds.isFinite, seconds > 0, seconds < 60 else { throw ExtensionCallError.invalidRequest }
            frames.append(Int(ceil(seconds * 30)) + 10)
        }
        try JSONEncoder().encode(frames).write(to: job.folder.appending(path: "frames.json"), options: .atomic)
        let resources = item.container.appending(path: "Contents/Extensions/Service.appex/Contents/Resources")
        let template = try String(contentsOf: resources.appending(path: "PlanVideoTemplates/index.tsx"), encoding: .utf8)
        try document.composition(template: template, frames: frames, style: approval.settings.style)
            .write(to: project.appending(path: "index.tsx"), options: .atomic)
        let renderer = ExtensionRenderJob(extensionID: id, session: approval.id.uuidString, composition: "PlanVideo")
        let movie = try await renderer.run(root: project, bin: resources.appending(path: "Renderer"), entry: "index.tsx",
            output: "candidate.mp4", current: { !Task.isCancelled }, verify: { _ = try await self.verify() })
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let audio = try await asset.loadTracks(withMediaType: .audio).first,
              try await track.load(.naturalSize) == CGSize(width: 1920, height: 1080),
              try await abs(track.load(.nominalFrameRate) - 30) < 0.01,
              try await abs(asset.load(.duration).seconds - Double(frames.reduce(0, +)) / 30) < 0.1,
              try await audio.load(.timeRange).duration.seconds >= Double(frames.reduce(0, +)) / 30 - 0.5
        else { throw PlanVideoFailure("Invalid acceptance render.") }
        _ = try await verify()
        let target = job.folder.appending(path: "video.mp4")
        try FileManager.default.moveItem(at: movie, to: target)
        return target
    }

    private func playback(_ movie: URL) async throws {
        let player = AVPlayer(url: movie)
        player.isMuted = true
        show(PlanVideoPlayback(player: player).aspectRatio(16 / 9, contentMode: .fit))
        player.play()
        defer { player.pause() }
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            if player.status == .readyToPlay && player.currentTime().seconds > 1 { return }
        }
        throw PlanVideoFailure("Playback did not advance.")
    }
}
