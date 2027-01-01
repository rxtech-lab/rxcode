import RxCodeExtensionBuild
import RxAuthSwift
import AVKit
import NaturalLanguage
import RxCodeCore
import RxCodeExtensionSDK
import SwiftUI
import UniformTypeIdentifiers

struct PlanVideoCard: View {
    @Environment(AppState.self) private var state
    let plan: UUID
    let version: CodingPlan.Version
    let editable: Bool
    @State private var settings = PlanVideoSettings()
    @State private var interaction: UUID?
    @State private var picking = false
    @State private var selected: PlanAgentSelection?
    @State private var message: String?
    @State private var installing = false
    @State private var refining = false
    @State private var feedback = ""
    @State private var sceneIndex = -1
    @State private var sceneVoice: String?
    @State private var voices: [String] = []
    @State private var price: Double?
    @State private var speechIssue: String?
    @State private var checkingSpeech = true
    @State private var refreshSpeech = UUID()
    @State private var history: [Take] = []
    @State private var current: UUID?
    @State private var player: AVPlayer?
    @State private var active = true
    @State private var busy = false
    @State private var setup = false
    private let hub = VideoHub.shared
    private let catalog = ExtensionCatalogController.shared
    private let preferences = "FlowcyCut.PlanVideo.Settings"
    private var task: VideoTask? {
        guard let job = hub.jobs[plan], job.account == state.rxUser?.id else { return nil }
        return job
    }
    private var model: AgentModel? { state.videoModels.first { state.videoSelection($0) == settings.selection } }
    private var brief: String { PlanVisualBlock.first(.planVideo, in: version.markdown)?.content ?? "" }
    private var ready: Bool { VideoExtension.permitted && state.isSignedIn && editable }
    private var take: Take? { history.first { $0.id == current && $0.movie != nil } }
    private var recovery: Take? {
        history.first { $0.movie == nil && $0.approval.revision == version.id && $0.owned }
    }

    nonisolated struct Take: Identifiable, Sendable {
        let approval: PlanVideoLedger.Approval
        let folder: URL
        let movie: URL?
        let owned: Bool
        let localRetry: Bool
        let uncertain: Bool
        let sceneDigest: String?
        let scenes: PlanVideoDocument?
        var id: UUID { approval.id }

        static func list(root: URL, account: String?) -> [Self] {
            let fm = FileManager.default
            let hash = account.map { PlanVideoLedger.digest(Data($0.utf8)) }
            var values: [Self] = []
            for owner in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                let owned = owner.lastPathComponent == hash
                for folder in (try? fm.contentsOfDirectory(at: owner, includingPropertiesForKeys: nil)) ?? [] {
                    let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
                    let movie = names.contains("video.mp4") ? folder.appending(path: "video.mp4") : nil
                    guard owned || movie != nil,
                          let data = try? Data(contentsOf: folder.appending(path: "approval.json")),
                          let approval = try? JSONDecoder().decode(PlanVideoLedger.Approval.self, from: data),
                          approval.id.uuidString == folder.lastPathComponent, approval.account == owner.lastPathComponent else { continue }
                    let uncertain = names.filter { $0.hasPrefix("direction-") || $0.hasPrefix("speech-") }.contains { name in
                        guard name.hasSuffix(".json"), let bytes = try? Data(contentsOf: folder.appending(path: name)),
                              let receipt = try? JSONDecoder().decode(PlanVideoLedger.Receipt.self, from: bytes) else { return false }
                        return receipt.state == .unknown || receipt.state == .submitting
                    }
                    let raw = owned ? try? Data(contentsOf: folder.appending(path: "scenes.json")) : nil
                    let scenes = raw.flatMap { try? PlanVideoDocument.checked($0) }
                    values.append(Self(approval: approval, folder: folder, movie: movie, owned: owned,
                                       localRetry: names.contains("frames.json"), uncertain: uncertain, sceneDigest: raw.map(PlanVideoLedger.digest), scenes: scenes))
                }
            }
            return values.sorted { $0.approval.created > $1.approval.created }
        }
    }

    var body: some View {
        PlanVisualCard(kind: .planVideo) {
            if !brief.isEmpty { Text(brief).font(.callout).textSelection(.enabled) }
            if PlanVisualBlock.find(in: version.markdown, includeDuplicates: true).filter({ $0.kind == .planVideo }).count > 1 {
                Text("Only one Plan Video is supported. Additional briefs are preserved as Markdown.").foregroundStyle(.secondary)
            }
            if let task, task.running {
                progress(task)
            } else {
                if let player, let take { playback(player, take) }
                if editable {
                    if !ready { availability }
                    else if take == nil || setup { configuration }
                    if let recovery, take == nil || recovery.approval.created > (take?.approval.created ?? .distantPast) {
                        if recovery.localRetry && ready {
                            Button("Retry Local Render") { begin(retry: recovery) }
                        } else {
                            if recovery.uncertain { Text(PlanVideoLedger.unknown).foregroundStyle(.orange) }
                            if ready, recovery.scenes != nil {
                                Text("Reuse the checked scenes and saved speech. Only missing narration will use Flowcy.")
                                    .font(.caption).foregroundStyle(.secondary)
                                Button("Approve Remaining Narration") { begin(resume: recovery) }
                            }
                        }
                    }
                }
                if let task, !task.completed { Text(task.activity).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            if let message { Text(message).foregroundStyle(.secondary).textSelection(.enabled) }
        } actions: {
            if let task, task.running { Button("Cancel") { task.cancel() } }
        }
        .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: .circle) } }
        .sheet(isPresented: $installing) {
            if let item = VideoExtension.item {
                ExtensionInstallSheet(enabling: item)
            } else if let item = catalog.available.first(where: { $0.id == VideoExtension.id }) {
                ExtensionInstallSheet(item: item, updating: false)
            }
        }
        .sheet(isPresented: $refining) { refinement }
        .task(id: state.rxUser?.id) {
            active = true
            if let data = UserDefaults.standard.data(forKey: preferences),
               let saved = try? JSONDecoder().decode(PlanVideoSettings.self, from: data) { settings = saved }
            else {
                let language = NLLanguageRecognizer.dominantLanguage(for: version.markdown)?.rawValue
                for code in [language, Locale.preferredLanguages.first].compactMap({ $0 }) {
                    if let match = PlanVideoSettings.voices.keys.first(where: { $0.prefix(2) == code.prefix(2) }) {
                        settings.language = match
                        break
                    }
                }
            }
            try? await catalog.loadInstalledMetadata()
            await restore()
        }
        .task(id: ready ? state.rxUser?.id : nil) {
            guard ready else { picking = false; hub.close(plan); return }
            await state.refreshFlowcyModels()
            if settings.selection == nil { settings.selection = state.videoModels.first.map(state.videoSelection) }
        }
        .task(id: ready ? (state.rxUser?.id ?? "") + "/" + settings.voice + refreshSpeech.uuidString : nil) {
            price = nil
            speechIssue = nil
            checkingSpeech = true
            guard ready, let account = state.rxUser?.id else { return }
            let speech = PlanSpeech(state: state, account: account, session: state.rxAuth.planSession)
            do {
                let model = try await speech.model(voice: settings.voice)
                let available = try await speech.voices()
                try Task.checkCancellation()
                guard available.contains(settings.voice) else { throw PlanVideoFailure("Choose an available speech language.") }
                price = model.perThousand
                hub.remember(available, account: account)
            } catch {
                guard !Task.isCancelled else { return }
                speechIssue = error.localizedDescription
            }
            checkingSpeech = false
        }
        .task(id: task?.running) { if task?.running == false { await restore() } }
        .onChange(of: state.rxUser?.id) { _, _ in
            history = history.filter { $0.movie != nil && !$0.owned }
            picking = false
            refining = false
            voices = []
            hub.close(plan)
        }
        .onDisappear { active = false; player?.pause(); hub.close(plan) }
    }

    private func restore() async {
        let root = VideoTask.root.appending(path: plan.uuidString)
        let account = state.rxUser?.id
        let values = await Task.detached { Take.list(root: root, account: account) }.value
        guard active, account == state.rxUser?.id, !Task.isCancelled else { return }
        history = values
        let latest = values.first { $0.movie != nil && $0.approval.revision == version.id } ?? values.first { $0.movie != nil }
        if let latest { select(latest) }
    }

    private func select(_ take: Take) {
        player?.pause()
        current = take.id
        player = take.movie.map(AVPlayer.init(url:))
        setup = false
    }

    @ViewBuilder private var availability: some View {
        if !VideoExtension.enabled {
            if #available(macOS 26.2, *), ProcessInfo.processInfo.machineSupportsVideo {
                Button(VideoExtension.item == nil ? "Install FlowcyCut" : "Enable FlowcyCut") {
                    perform {
                        if VideoExtension.item == nil {
                            try await catalog.refresh()
                            guard catalog.available.contains(where: { $0.id == VideoExtension.id }) else {
                                throw PlanVideoFailure("FlowcyCut is unavailable in this Marketplace. The brief is saved.")
                            }
                        }
                        installing = true
                    }
                }
            } else {
                Text("Generation requires Apple Silicon and macOS 26.2 or later.")
            }
        } else if !state.isSignedIn {
            Button("Sign In with Flowcy") { perform { try await state.rxAuth.signIn() } }
        } else if let manifest = VideoExtension.item?.manifest {
            Button("Review Permissions") {
                perform { let store = ExtensionPermissionStore.shared
                    for permission in manifest.permissions where permission.risk == .high && store.decision(for: permission, identity: manifest.id) == .reject {
                        try await store.set(.skip, permission: permission, identity: manifest.id)
                    }
                    try await store.review(manifest: manifest, identity: manifest.id) }
            }
        }
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 13) {
            Button {
                perform {
                    let token = try await hub.openPicker(plan)
                    guard active else { hub.close(plan); return }
                    interaction = token
                    selected = nil
                    picking = true
                }
            } label: {
                Label(model.map { ($0.provider == .localAgent ? "On this Mac · " : "Flowcy · ") + $0.displayName } ?? "Choose an available model", systemImage: "cpu")
            }
            .popover(isPresented: $picking, arrowEdge: .bottom) {
                VStack(alignment: .leading) {
                    ComposerModelList(sections: state.videoSections, remote: nil, refreshing: state.flowcyModelRequestID != nil,
                        selectedKey: model?.key ?? "", goBack: nil) { chosen in
                        selected = state.videoSelection(chosen)
                        picking = false
                    }
                    Text("CLI, ACP and remote agents are unavailable because they cannot enforce tool isolation.")
                        .font(.caption).foregroundStyle(.secondary).frame(width: 254, alignment: .leading).padding(12)
                }.task { await state.refreshFlowcyModels(forceRefresh: true) }
            }
            .onChange(of: picking) { _, open in
                guard !open, let token = interaction else { return }
                interaction = nil
                let choice = selected
                perform {
                    if let selection = try await hub.finishPicker(plan, token: token, selection: choice), active {
                        settings.selection = selection
                    }
                }
            }
            if let error = state.flowcyModelError { Text(error).font(.caption) }
            HStack(alignment: .top, spacing: 10) {
                ForEach(PlanVideoSettings.Style.allCases, id: \.self) { style in
                    Button { settings.style = style } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            if let url = VideoExtension.resources?.appending(path: "StylePreviews/\(style.rawValue).png"),
                               let image = NSImage(contentsOf: url) {
                                Image(nsImage: image).resizable().aspectRatio(16/9, contentMode: .fit)
                                    .clipShape(.rect(cornerRadius: 7))
                                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(
                                        settings.style == style ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: 2) }
                            }
                            Text(style.rawValue).font(.caption).fontWeight(settings.style == style ? .bold : .regular)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }
            }
            Picker("Length", selection: $settings.length) {
                ForEach(PlanVideoSettings.Length.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Language", selection: $settings.language) {
                ForEach(PlanVideoSettings.voices.keys.sorted(), id: \.self) {
                    Text(Locale.current.localizedString(forIdentifier: $0) ?? $0).tag($0)
                }
            }.onChange(of: settings.language) { settings.voiceOverride = nil }
            DisclosureGroup("Full plan · \(version.markdown.count) characters") {
                ScrollView { Text(version.markdown).font(.caption).textSelection(.enabled) }.frame(maxHeight: 160)
            }
            Text("\(model?.provider == .localAgent ? "Your Mac" : "Flowcy") directs once and corrects up to twice. Flowcy narrates each scene once. Rendering runs on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
            Group {
                if checkingSpeech { Text("Checking speech availability…") }
                else if let speechIssue {
                    HStack {
                        Text(speechIssue).foregroundStyle(.orange)
                        Button("Retry") { refreshSpeech = UUID() }
                    }
                }
                else if let price {
                    Text("Speech rate · \(price, format: .currency(code: "USD").precision(.fractionLength(2...5))) per 1,000 characters. Total usage depends on the script.")
                } else { Text("Speech usage depends on the script. No price estimate is available.") }
            }.font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Generate Video", systemImage: "play.fill") { begin() }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(model == nil || busy || checkingSpeech || speechIssue != nil)
                    .accessibilityIdentifier("plan-video-generate")
                if take != nil { Button("Cancel") { setup = false } }
            }
        }
    }

    private func progress(_ task: VideoTask) -> some View {
        VStack(alignment: .leading) {
            if let image = task.preview { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit) }
            ProgressView(value: task.progress) { Text(task.activity) }
        }
    }

    @ViewBuilder private func playback(_ player: AVPlayer, _ take: Take) -> some View {
        if take.approval.revision != version.id { Label("Earlier plan version", systemImage: "clock") }
        PlanVideoPlayback(player: player).id(take.id)
            .aspectRatio(16/9, contentMode: .fit).clipShape(.rect(cornerRadius: 8))
        HStack {
            if editable && ready {
                Button("Refine") {
                    feedback = ""
                    sceneIndex = -1
                    settings = take.approval.settings
                    refining = true
                }.disabled(!take.owned || take.scenes == nil)
                Button("Regenerate") { setup = true }
            }
            Button("Save MP4") { export(take) }
            Menu("Versions") {
                ForEach(history.filter { $0.movie != nil }) { item in
                    Button(item.approval.created.formatted()) { select(item) }
                }
            }
        }.controlSize(.small)
    }

    private var refinement: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Refine Plan Video").font(.title2.bold())
            Picker("Scene", selection: $sceneIndex) {
                Text("All scenes").tag(-1)
                if let scenes = take?.scenes?.scenes {
                    ForEach(scenes.indices, id: \.self) { i in Text(scenes[i].title).tag(i) }
                }
            }
            TextField("Describe the change", text: $feedback, axis: .vertical).lineLimit(3...6)
            Picker("Voice", selection: $sceneVoice) {
                Text("Language default").tag(String?.none)
                ForEach(voices, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Text(feedback.isEmpty && sceneVoice != settings.voiceOverride
                ? "Flowcy will narrate all scenes again with the new voice. The script and visuals stay the same."
                : "\(model?.provider == .localAgent ? "Your Mac" : "Flowcy") will revise \(sceneIndex < 0 ? "all scenes" : "scene " + String(sceneIndex + 1)) with up to two corrections. Flowcy narrates changed text. Changing the voice regenerates all speech. The previous video stays available.")
                .foregroundStyle(.secondary)
            Spacer()
            HStack {
                Spacer()
                Button("Cancel") { refining = false }
                Button("Generate Video") {
                    settings.voiceOverride = sceneVoice
                    refining = false
                    begin(refine: true)
                }.buttonStyle(.borderedProminent).disabled(feedback.isEmpty && sceneVoice == settings.voiceOverride)
            }
        }.padding(22).frame(width: 460, height: 380)
        .task {
            sceneVoice = settings.voiceOverride
            if let account = state.rxUser?.id {
                let speech = PlanSpeech(state: state, account: account, session: state.rxAuth.planSession)
                voices = (try? await speech.voices().filter { $0.hasPrefix(settings.language + "-") }) ?? []
            }
        }
    }

    private func begin(retry: Take? = nil, refine: Bool = false, resume: Take? = nil) {
        guard let account = state.rxUser?.id, !busy, task?.running != true else { return }
        var instructions = ""
        let voiceOnly = refine && feedback.isEmpty && take?.sceneDigest != nil
        if refine && !voiceOnly {
            guard let scenes = take?.scenes, let bytes = try? JSONEncoder().encode(scenes) else { return }
            let scope = sceneIndex < 0 ? "all scenes" : "only scene \(sceneIndex + 1)"
            instructions = "Change \(scope). \(feedback)\nPrior scenes\n" + String(decoding: bytes, as: UTF8.self)
        }
        let approval = retry?.approval ?? .init(plan: plan, revision: version.id, settings: resume?.approval.settings ?? settings, account: account,
            session: state.rxAuth.planSession, source: version.markdown, instructions: (voiceOnly ? take : resume)?.sceneDigest ?? instructions,
            editedScene: refine && !voiceOnly && sceneIndex >= 0 ? sceneIndex : nil)
        let job = VideoTask(state: state, account: account, approval: approval,
                            prior: resume?.folder ?? (take?.owned == true ? take?.folder : nil),
                            localOnly: retry != nil, resumeSpeech: resume != nil || voiceOnly)
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: preferences)
        player?.pause()
        perform { try await hub.start(job) }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await action() } catch { if active { message = error.localizedDescription } }
        }
    }

    private func export(_ take: Take) {
        guard let movie = take.movie else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Plan Video.mp4"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            perform {
                try await Task.detached {
                    try Data(contentsOf: movie, options: .mappedIfSafe).write(to: url, options: .atomic)
                }.value
            }
        }
    }
}

/// A composition fades in from black. Show a frame from inside the first scene
/// until the viewer chooses to play. Native controls take over from there.
struct PlanVideoPlayback: View {
    let player: AVPlayer
    @State private var poster: NSImage?
    @State private var started = false

    var body: some View {
        ZStack {
            VideoPlayer(player: player)
            if !started, let poster {
                Button {
                    started = true
                    player.play()
                } label: {
                    Image(nsImage: poster).resizable().scaledToFit()
                        .overlay(alignment: .bottomLeading) {
                            Image(systemName: "play.fill").font(.title2)
                                .foregroundStyle(.white).padding(16)
                                .background(.black.opacity(0.68), in: Circle()).padding(12)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Play Plan Video")
            }
        }
        .onReceive(player.publisher(for: \.timeControlStatus)) { if $0 == .playing { started = true } }
        .task {
            guard let asset = player.currentItem?.asset else { return }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.maximumSize = CGSize(width: 1440, height: 810)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            guard let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 else { return }
            let time = CMTime(seconds: min(duration.seconds * 0.45, 2), preferredTimescale: 30)
            if let frame = try? await generator.image(at: time), !Task.isCancelled {
                poster = NSImage(cgImage: frame.image, size: .zero)
            }
        }
    }
}

private extension ProcessInfo {
    var machineSupportsVideo: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }
}
