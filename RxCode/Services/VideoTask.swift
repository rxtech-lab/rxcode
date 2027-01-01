import RxAuthSwift
import AVFoundation
import AppKit
import Observation
import RxCodeCore
import RxCodeExtensionSDK

@MainActor @Observable final class VideoTask {
    typealias Approval = PlanVideoLedger.Approval
    let state: AppState
    let approval: Approval
    let account: String
    let session: UUID
    let digest: String
    var running = true
    var started = false
    var completed = false
    var activity = "Checking FlowcyCut…"
    var fraction = 0.0
    var progress: Double { rendering.map { 0.65 + 0.35 * Double($0.progress) / 100 } ?? fraction }
    var preview: NSImage?
    var rendering: ExtensionRenderJob?
    private var speechScene: Int?
    private var worker: Task<Void, Never>?
    private var isCancelled = false
    private let localOnly: Bool
    private let resumeSpeech: Bool
    private var prior: URL?
    static var root: URL { AppSupport.bundleScopedURL.appending(path: "PlanVideos") }

    init(state: AppState, account: String, approval: Approval, prior: URL?, localOnly: Bool = false, resumeSpeech: Bool = false) {
        self.state = state
        self.account = account
        self.approval = approval
        self.session = state.rxAuth.planSession
        self.digest = VideoExtension.item?.verification?.sha256 ?? ""
        self.localOnly = localOnly
        self.resumeSpeech = resumeSpeech
        self.prior = prior
    }

    var isCurrent: Bool {
        !isCancelled && VideoExtension.permitted && VideoExtension.item?.verification?.sha256 == digest &&
            state.rxAuth.planSession == session && state.isSignedIn && state.rxUser?.id == account &&
            PlanVideoLedger.digest(Data(account.utf8)) == approval.account && (localOnly || session == approval.session)
    }

    func consumeSpeech(_ scene: Int) -> Bool {
        guard running, speechScene == scene else { return false }
        speechScene = nil
        return true
    }

    func start() {
        guard !started, isCurrent else { return }
        started = true
        worker = Task {
            let monitor = Task {
                while !Task.isCancelled && running {
                    if !isCurrent { cancel(); break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            defer { monitor.cancel(); running = false; worker = nil; rendering = nil }
            do {
                try await generate()
                activity = "Video attached"
                completed = true
            } catch {
                let message = error.localizedDescription
                activity = message.contains(PlanVideoLedger.unknown) ? message :
                    (isCancelled || error is CancellationError ? "Cancelled" : message)
            }
        }
    }

    func cancel() {
        guard running else { return }
        isCancelled = true
        activity = "Cancellation requested"
        if !started { running = false; activity = "Cancelled" }
        worker?.cancel()
        rendering?.cancel()
    }

    private func authorize() async throws {
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        _ = try await VideoExtension.verify(digest)
        guard isCurrent else { throw CancellationError() }
    }

    private func generate() async throws {
        try await authorize()
        let ledger = try PlanVideoLedger(root: Self.root, approval: approval)
        let folder = ledger.folder
        let project = folder.appending(path: "render")
        let media = project.appending(path: "public")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        guard let resources = VideoExtension.resources else { throw ExtensionCallError.extensionBlocked }
        let bin = resources.appending(path: "Renderer")
        let template = try String(contentsOf: resources.appending(path: "PlanVideoTemplates/index.tsx"), encoding: .utf8)
        let settings = approval.settings
        if !localOnly {
            activity = "Checking model and voice…"
            let speech = PlanSpeech(state: state, account: account, session: session)
            _ = try await speech.model(voice: settings.voice)
            let voices = try await speech.voices()
            VideoHub.shared.remember(voices, account: account)
            guard voices.contains(settings.voice) else { throw PlanVideoFailure("Select another language or voice.") }
            let document: PlanVideoDocument
            if resumeSpeech {
                guard let prior, prior.deletingLastPathComponent().standardizedFileURL == folder.deletingLastPathComponent().standardizedFileURL else {
                    throw PlanVideoFailure("The previous narration belongs to another plan or account.")
                }
                let data = try Data(contentsOf: prior.appending(path: "scenes.json"))
                guard PlanVideoLedger.digest(data) == approval.instructions else { throw PlanVideoFailure("The selected scenes changed.") }
                document = try PlanVideoDocument.checked(data)
            } else {
                let model = try await checkedModel()
                let direction = try String(contentsOf: resources.appending(path: "PlanVideoTemplates/direction.txt"), encoding: .utf8)
                let prompt = """
                \(direction)
                Language \(settings.language). Style \(settings.style.rawValue). \(settings.length.guidance)
                \(approval.instructions)
                Approved plan
                \(approval.source)
                """
                document = try await direct(prompt, model: model, ledger: ledger, template: template, project: project, bin: bin)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(document).write(to: folder.appending(path: "scenes.json"), options: .atomic)
            var frames = [Int]()
            for (i, scene) in document.scenes.enumerated() {
                try await authorize()
                activity = "Narrating scene \(i + 1) of \(document.scenes.count)"
                fraction = 0.25 + 0.4 * Double(i) / Double(document.scenes.count)
                let file = media.appending(path: "scene-\(i).mp3")
                let input = Data((settings.voice + "\n" + scene.narration).utf8)
                let cacheKey = PlanVideoLedger.digest(input) + ".mp3"
                let cache = folder.appending(path: cacheKey)
                var reusable: Data?
                if let prior, prior.deletingLastPathComponent().standardizedFileURL == folder.deletingLastPathComponent().standardizedFileURL {
                    reusable = try? Data(contentsOf: prior.appending(path: cacheKey))
                    if reusable == nil {
                        reusable = try PlanVideoLedger.savedSpeech(in: prior, account: approval.account, index: i, input: input)
                    }
                }
                if let data = reusable {
                    try data.write(to: cache, options: .atomic)
                } else if !FileManager.default.fileExists(atPath: cache.path) {
                    speechScene = i
                    guard case .pending(let id) = try await VideoExtension.invoke("speech", capability: approval.id, scene: i),
                          id == approval.id, speechScene == nil else { throw ExtensionCallError.permissionDenied }
                    let bytes = try await ledger.perform(index: i, speech: true, input: input, authorize: { try await self.authorize() }) { key in
                        try await speech.generate(scene.narration, settings: settings, key: key)
                    }
                    try bytes.write(to: cache, options: .atomic)
                }
                try Data(contentsOf: cache).write(to: file, options: .atomic)
                let seconds = try await AVURLAsset(url: file).load(.duration).seconds
                guard seconds.isFinite, seconds > 0, seconds < 599 else { throw PlanVideoFailure("Invalid narration duration.") }
                frames.append(Int(ceil(seconds * 30)) + 10)
            }
            try JSONEncoder().encode(frames).write(to: folder.appending(path: "frames.json"), options: .atomic)
        }
        let document = try PlanVideoDocument.checked(Data(contentsOf: folder.appending(path: "scenes.json")))
        let frames = try JSONDecoder().decode([Int].self, from: Data(contentsOf: folder.appending(path: "frames.json")))
        try document.composition(template: template, frames: frames, style: settings.style)
            .write(to: project.appending(path: "index.tsx"), options: .atomic)
        activity = "Rendering on this Mac…"
        guard let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
              free > 64 * 1024 * 1024 else { throw PlanVideoFailure("Free disk space and retry the local render.") }
        let renderer = ExtensionRenderJob(extensionID: VideoExtension.id, session: approval.id.uuidString, composition: "PlanVideo")
        rendering = renderer
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(max(120, frames.reduce(0,+) / 2))) } catch { return }
            renderer.cancel("The local render exceeded the time limit. Your narration has been saved.")
        }
        defer { timeout.cancel() }
        let movie = try await renderer.run(root: project, bin: bin, entry: "index.tsx", output: "candidate.mp4",
            current: { self.isCurrent }, verify: { try await self.authorize() })
        let asset = AVURLAsset(url: movie)
        let expected = Double(frames.reduce(0,+)) / 30
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let audio = try await asset.loadTracks(withMediaType: .audio).first,
              try await track.load(.naturalSize) == CGSize(width: 1920, height: 1080),
              try await abs(track.load(.nominalFrameRate) - 30) < 0.01,
              try await abs(asset.load(.duration).seconds - expected) < 0.1,
              try await audio.load(.timeRange).duration.seconds >= expected - 0.5 else {
            throw PlanVideoFailure("The movie failed its audio, duration or video format checks.")
        }
        try await authorize()
        try FileManager.default.moveItem(at: movie, to: folder.appending(path: "video.mp4"))
        try? FileManager.default.removeItem(at: project)
    }

    private func checkedModel() async throws -> AgentModel {
        if approval.settings.selection?.providerID == AgentProvider.flowcy.rawValue {
            let live = try await state.flowcyChatModels(forceRefresh: true)
            guard live.contains(where: { $0.id == approval.settings.selection?.modelID }) else {
                throw PlanVideoFailure("The Flowcy model is unavailable. Select another model.")
            }
        }
        guard let selection = approval.settings.selection,
              let selected = state.videoModels.first(where: { state.videoSelection($0) == selection }),
              selected.id != AgentModel.flowcyDefaultID, selection == state.videoSelection(selected),
              await state.sanitizedEffort(selection.thinking, for: selected.provider, model: selected.id) == selection.thinking
        else { throw PlanVideoFailure("The directing model or its options changed. Choose a model again.") }
        return selected
    }

    private func direct(_ prompt: String, model: AgentModel, ledger: PlanVideoLedger, template: String,
                        project: URL, bin: URL) async throws -> PlanVideoDocument {
        var correction = ""
        for round in 0...2 {
            activity = round == 0 ? "Directing the video…" : "Correcting scenes · \(round) of 2"
            fraction = 0.05 + Double(round) * 0.05
            let input = prompt + correction
            guard try await checkedModel() == model else { throw PlanVideoFailure("Review the updated model.") }
            let bytes = try await ledger.perform(index: round, speech: false, input: Data(input.utf8),
                authorize: { try await self.authorize() }) { _ in
                let result = try await self.state.planningTurn(purpose: .planVideo, model: model, prompt: input,
                                                                cwd: ledger.folder.path)
                return Data(result.text.utf8)
            }
            do {
                let document = try PlanVideoDocument.checked(bytes)
                if let index = approval.editedScene {
                    guard let prior, prior.deletingLastPathComponent().standardizedFileURL == ledger.folder.deletingLastPathComponent().standardizedFileURL else {
                        throw PlanVideoFailure("The original scene is unavailable.")
                    }
                    let original = try PlanVideoDocument.checked(Data(contentsOf: prior.appending(path: "scenes.json")))
                    try document.checkEdit(of: original, scene: index)
                }
                let frames = Array(repeating: 90, count: document.scenes.count)
                try document.composition(template: template, frames: frames, style: approval.settings.style)
                    .write(to: project.appending(path: "index.tsx"), options: .atomic)
                for i in frames.indices {
                    activity = "Checking scene \(i + 1) of \(frames.count)"
                    try await authorize()
                    let url = try await previewFrame(root: project, bin: bin, frame: i * 90 + 65)
                    guard let image = NSImage(contentsOf: url) else { throw PlanVideoFailure("Scene \(i + 1) failed to draw.") }
                    preview = image
                }
                return document
            } catch let error as PlanVideoFailure {
                guard round < 2 else { throw error }
                correction = "\nCorrect this prior document. \(error.message)\n" + String(decoding: bytes, as: UTF8.self)
            }
        }
        throw PlanVideoFailure("No valid scenes.")
    }

    private func previewFrame(root: URL, bin: URL, frame: Int) async throws -> URL {
        let output = root.appending(path: "preview-\(frame).png")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        func resolved(_ url: URL) throws -> String {
            guard let path = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
            defer { free(path) }
            return String(cString: path)
        }
        process.arguments = ["-D", "BIN=" + (try resolved(bin)), "-D", "JOB=" + (try resolved(root)), "-p",
                             ExtensionRenderJob.profile, bin.appending(path: "motionswift").path,
                             "still", "--project", root.path, "--entry", "index.tsx", "--compiler=portable",
                             "PlanVideo", output.path, "--frame=\(frame)"]
        process.currentDirectoryURL = root
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "TMPDIR": root.path, "RXCODE_RENDER_DIRECTORY": root.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let deadline = ContinuousClock.now + .seconds(30)
        while process.isRunning {
            guard isCurrent else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw PlanVideoFailure("Scene preview timed out.") }
            try await Task.sleep(for: .milliseconds(75))
        }
        guard process.terminationStatus == 0 else { throw PlanVideoFailure("Scene preview failed to render.") }
        return output
    }
}
