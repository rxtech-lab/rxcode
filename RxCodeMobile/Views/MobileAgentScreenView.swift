import RxCodeCore
import RxCodeSync
import SwiftUI
import UIKit

@MainActor @Observable
final class MobileAgentScreen {
    var status: ScreenShareStatePayload?
    var image: UIImage?
    private(set) var frameDisplayID: UInt32?
    var watching = false
    var error: String?
    var actionError: String?
    private var frameSequence: UInt64 = 0
    private var inputSequence: UInt64 = 0
    @ObservationIgnored private var computerUseStreamID: UUID?
    @ObservationIgnored private var viewerID = UUID()
    @ObservationIgnored private var lastFrame = ContinuousClock.now
    @ObservationIgnored private var retriedSession = false
    @ObservationIgnored private var preferredDisplay: UInt32?
    @ObservationIgnored private var peer = ""
    @ObservationIgnored private var dimension = 0
    @ObservationIgnored private var motion = ScreenShareMotion.dataSaver
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private var keepAliveTask: Task<Void, Never>?
    @ObservationIgnored private var inputQueue: AsyncStream<RemoteInputPayload>.Continuation?
    @ObservationIgnored private var inputSender: Task<Void, Never>?

    var hasControl: Bool {
        computerUseStreamID == nil && watching && status?.status == .active && status?.controlGranted == true && status?.sessionID != nil
    }

    func reset() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        requestTask?.cancel()
        requestTask = nil
        clearSession()
        preferredDisplay = nil
        computerUseStreamID = nil
        watching = false
        error = nil
    }

    private func clearSession() {
        actionError = nil
        viewerID = UUID()
        stopSendingInput()
        frameDisplayID = nil
        status = nil
        image = nil
        frameSequence = 0
        inputSequence = 0
    }

    func start(state: MobileAppState, dimension: Int, motion: ScreenShareMotion = .dataSaver, computerUseStreamID: UUID? = nil) {
        guard !watching else { return }
        reset()
        self.computerUseStreamID = computerUseStreamID
        watching = true
        peer = state.pairedDesktopPubkey
        lastFrame = .now
        retriedSession = false
        setQuality(dimension: dimension, motion: motion)
        keepAliveTask = Task {
            while !Task.isCancelled {
                guard state.isPaired, state.pairedDesktopPubkey == peer else { reset(); return }
                let silence = lastFrame.duration(to: .now)
                guard silence < .seconds(30) else {
                    stop(state: state)
                    error = "The Mac did not respond."
                    return
                }
                let request = nextRequest(after: silence)
                // A half-open socket can block a write. Keep the timer independent
                // so a missing reply still leads to a retry on the warm relay.
                requestTask?.cancel()
                requestTask = Task { [client = state.client, peer] in
                    if silence >= .seconds(6) { await client.fallBackToRelay(forPeer: peer) }
                    guard !Task.isCancelled else { return }
                    try? await client.send(.screenShareRequest(request), toHex: peer)
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func setQuality(dimension: Int, motion: ScreenShareMotion) {
        self.dimension = dimension
        self.motion = motion
    }

    private func nextRequest(after silence: Duration) -> ScreenShareRequestPayload {
        // The Mac expires abandoned sessions after 15 seconds. Only restart
        // automatically if the host can distinguish late replies by viewer ID.
        if silence >= .seconds(15), !retriedSession, status?.viewerID == viewerID {
            retriedSession = true
            clearSession()
        }
        if let status, status.status == .active, let id = status.sessionID {
            return .init(action: .keepAlive, sessionID: id, viewerID: silence >= .seconds(6) ? viewerID : nil)
        }
        let tier = ScreenShareResolution(rawValue: dimension)
        return .init(action: computerUseStreamID == nil ? .start : .startComputerUse,
                     computerUseStreamID: computerUseStreamID, displayID: computerUseStreamID == nil ? preferredDisplay : nil,
                     maxDimension: tier?.rawValue, adaptiveResolution: tier == nil,
                     framesPerSecond: Double(motion.rawValue), viewerID: viewerID)
    }

    func stop(state: MobileAppState) {
        let id = status?.sessionID
        let peer = self.peer
        reset()
        if let id { Task { try? await state.client.send(.screenShareRequest(.init(action: .stop, sessionID: id)), toHex: peer) } }
    }

    func receive(_ next: ScreenShareStatePayload, state: MobileAppState) {
        guard watching else {
            if next.status == .active, let sessionID = next.sessionID {
                Task { try? await state.sendAgentPayload(.screenShareRequest(.init(action: .stop, sessionID: sessionID))) }
            }
            return
        }
        guard state.pairedDesktopPubkey == peer, next.viewerID == nil || next.viewerID == viewerID else { return }
        if computerUseStreamID != nil, next.viewerID != viewerID { return }
        if let id = status?.sessionID, next.sessionID != id { return }
        if next.status == .stopped && status == nil && next.viewerID == nil { return }
        switch next.status {
        case .denied, .failed, .stopped:
            keepAliveTask?.cancel()
            requestTask?.cancel()
            watching = false
        case .active:
            preferredDisplay = next.activeDisplayID
            if let message = next.message { actionError = message }
        case .starting: break
        }
        status = next
        if next.status != .active || (next.canWakeScreen == true && next.activeDisplayID == nil)
            || (next.activeDisplayID != nil && next.activeDisplayID != frameDisplayID) {
            image = nil
            frameDisplayID = nil
        }
        if !hasControl {
            stopSendingInput()
        } else if inputQueue == nil {
            // The Mac discards out-of-order sequence numbers. Send taps and keystrokes in one stream.
            let (events, queue) = AsyncStream<RemoteInputPayload>.makeStream()
            inputQueue = queue
            inputSender = Task { [client = state.client, peer = state.pairedDesktopPubkey] in
                for await event in events {
                    guard !Task.isCancelled else { return }
                    try? await client.send(.remoteInput(event), toHex: peer)
                }
            }
        }
    }

    func receive(_ frame: ScreenFramePayload, state: MobileAppState) {
        guard watching, state.pairedDesktopPubkey == peer, status?.status == .active,
              status?.sessionID == frame.sessionID, frame.seq > frameSequence else { return }
        frameSequence = frame.seq

        let ack = ScreenFrameAckPayload(sessionID: frame.sessionID, seq: frame.seq)
        Task { [client = state.client, peer] in try? await client.send(.screenFrameAck(ack), toHex: peer) }
        guard status?.activeDisplayID == nil || status?.activeDisplayID == frame.displayID else { return }
        guard let decoded = UIImage(data: frame.jpeg) else { return }
        lastFrame = .now
        retriedSession = false
        image = decoded
        frameDisplayID = frame.displayID
    }

    private func stopSendingInput() {
        inputSender?.cancel()
        inputQueue?.finish()
        inputSender = nil
        inputQueue = nil
    }

    func input(_ kind: RemoteInputPayload.Kind, x: Double? = nil, y: Double? = nil,
               text: String? = nil, key: String? = nil) {
        guard hasControl, image != nil, let frameDisplayID, let id = status?.sessionID, let inputQueue else { return }
        inputSequence += 1
        let event = RemoteInputPayload(sessionID: id, seq: inputSequence, kind: kind, displayID: frameDisplayID, x: x, y: y, text: text, key: key)
        inputQueue.yield(event)
    }

    func insertText(_ text: String) {
        switch text {
        case "\n", "\r", "\r\n": input(.key, key: "return")
        case "\t": input(.key, key: "tab")
        default:
            var remaining = text[...]
            while !remaining.isEmpty {
                let chunk = remaining.prefix(RemoteInputPayload.textLimit)
                input(.text, text: String(chunk))
                remaining = remaining[chunk.endIndex...]
            }
        }
    }
}

extension View {
    func macScreenViewer(isPresented: Binding<Bool>, state: MobileAppState) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: {
            state.agentScreen.stop(state: state)
        }) {
            MobileAgentScreenView().environmentObject(state)
        }
    }
}

struct MobileAgentScreenView: View {
    var computerUseStreamID: UUID? = nil
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("remoteScreenResolution") private var preferredDimension = 0
    @AppStorage("remoteScreenMotion") private var preferredMotion = ScreenShareMotion.dataSaver
    @State private var showingResolution = false
    @State private var resolutionError: String?
    @State private var showingDisplays = false
    @State private var selectionError: String?
    @State private var showingKeyboard = false
    private var screen: MobileAgentScreen { state.agentScreen }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            screenContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container)
        }
        .overlay(alignment: .top) { topControls }
        .overlay(alignment: .bottom) {
            if screen.hasControl { controlActions }
        }
        .sheet(isPresented: $showingResolution) { resolutionSheet }
        .alert("Screen Sharing", isPresented: Binding(
            get: { screen.actionError != nil }, set: { if !$0 { screen.actionError = nil } }
        )) {
            Button("OK") { screen.actionError = nil }
        } message: { Text(screen.actionError ?? "") }
        .alert("Couldn’t Change Stream Quality", isPresented: Binding(
            get: { resolutionError != nil }, set: { if !$0 { resolutionError = nil } }
        )) {
            Button("OK") { resolutionError = nil }
        } message: { Text(resolutionError ?? "") }
        .sheet(isPresented: $showingDisplays) {
            NavigationStack {
                List(screen.status?.displays ?? []) { display in
                    Button {
                        MobileHaptics.buttonTap()
                        showingDisplays = false
                        guard let session = screen.status?.sessionID else { return }
                        Task {
                            do {
                                try await state.sendAgentPayload(.screenShareRequest(.init(
                                    action: .selectDisplay, sessionID: session, displayID: display.id
                                )))
                            } catch { selectionError = error.localizedDescription }
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(display.name)
                                Text("\(display.width) × \(display.height)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if display.id == screen.status?.activeDisplayID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .accessibilityAddTraits(display.id == screen.status?.activeDisplayID ? .isSelected : [])
                }
                .navigationTitle("Choose Display")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { showingDisplays = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("Couldn’t Switch Display", isPresented: Binding(get: { selectionError != nil }, set: { if !$0 { selectionError = nil } })) {
            Button("OK") { selectionError = nil }
        } message: { Text(selectionError ?? "") }
        .background {
            if screen.hasControl && showingKeyboard {
                MobileRemoteKeyboard(
                    onText: screen.insertText,
                    onDelete: { screen.input(.key, key: "delete") },
                    onDismiss: { showingKeyboard = false }
                )
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-mac-viewer")
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: screen.hasControl) { _, granted in showingKeyboard = granted }
        .onAppear { screen.start(state: state, dimension: preferredDimension, motion: preferredMotion, computerUseStreamID: computerUseStreamID) }
        .onChange(of: state.activePairedDesktop?.id) { dismiss() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { dismiss() } }
    }

    @ViewBuilder
    private var screenContent: some View {
        if let status = screen.status, status.status == .active, status.canWakeScreen == true, status.activeDisplayID == nil {
            ContentUnavailableView("No Active Display", systemImage: "display",
                                   description: Text("Tap Wake Screen to turn on the Mac’s display."))
        } else if let image = screen.image {
            MobileZoomableImage(image: image, label: String(localized: "Mac Screen"), onTap: sendClick)
                .id(screen.frameDisplayID)
        } else if screen.status?.status != .active, let message = screen.status?.message ?? screen.error {
            ContentUnavailableView("Screen Unavailable", systemImage: "display", description: Text(message))
        } else {
            switch screen.status?.status {
            case .stopped: ContentUnavailableView("Screen Sharing Ended", systemImage: "display")
            case .denied, .failed: ContentUnavailableView("Screen Unavailable", systemImage: "display")
            default: ProgressView("Connecting to Mac…")
            }
        }
    }

    private func sendClick(_ point: CGPoint) {
        guard screen.hasControl else { return }
        MobileHaptics.buttonTap()
        screen.input(.click, x: Double(point.x), y: Double(point.y))
    }

    private var topControls: some View {
        HStack(spacing: 8) {
            Button("Close Mac Screen", systemImage: "xmark") {
                MobileHaptics.buttonTap()
                dismiss()
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            Spacer(minLength: 0)
            if computerUseStreamID != nil {
                Label("Following Codex", systemImage: "eye")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect()
                    .accessibilityIdentifier("computer-use-viewer")
            }
            if computerUseStreamID == nil, screen.status?.status == .active, screen.status?.canWakeScreen == true {
                Button("Wake Screen", systemImage: "sun.max") {
                    sendControlRequest(.wakeScreen)
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
            }
            if screen.status?.status == .active, screen.status?.captureMaxDimension != nil {
                Button("Stream Quality", systemImage: "slider.horizontal.3") {
                    MobileHaptics.buttonTap()
                    showingResolution = true
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
            }
            if computerUseStreamID == nil, let status = screen.status, status.status == .active, status.displays.count > 1 {
                Button("Choose Display", systemImage: "display.2") {
                    MobileHaptics.buttonTap()
                    showingDisplays = true
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
            }
            if computerUseStreamID == nil && !screen.hasControl && screen.status?.status == .active && state.agentHub.remoteAccess.allowsControl {
                ViewThatFits(in: .horizontal) {
                    controlButton.fixedSize()
                    controlButton.labelStyle(.iconOnly).buttonBorderShape(.circle)
                }
            }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private var controlButton: some View {
        Button("Control", systemImage: "cursorarrow.click") {
            sendControlRequest(.requestControl)
        }
    }

    private var resolutionSheet: some View {
        NavigationStack {
            List {
                if screen.status?.targetFramesPerSecond != nil {
                    Section("Frame Rate") {
                        ForEach(ScreenShareMotion.allCases, id: \.rawValue) { mode in
                            Button {
                                applySettings(dimension: preferredDimension, motion: mode)
                            } label: {
                                HStack {
                                    Text(mode == .smooth ? "Smooth" : "Data Saver")
                                    Spacer()
                                    Text("\(mode.rawValue) FPS").foregroundStyle(.secondary)
                                    if preferredMotion == mode { Image(systemName: "checkmark") }
                                }
                            }
                            .accessibilityIdentifier("remote-frame-rate-\(mode.rawValue)")
                            .accessibilityAddTraits(preferredMotion == mode ? .isSelected : [])
                        }
                    }
                }
                Section {
                    resolutionRow("Auto", dimension: 0)
                    ForEach(ScreenShareResolution.allCases, id: \.rawValue) { tier in
                        resolutionRow(tier.label, dimension: tier.rawValue)
                    }
                    if let image = screen.image?.cgImage {
                        LabeledContent("Current Frame", value: "\(image.width) × \(image.height)")
                    }
                } header: {
                    Text("Resolution")
                } footer: {
                    Text("Auto adjusts the stream resolution as your connection speed changes.")
                }
            }
            .navigationTitle("Stream Quality")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { showingResolution = false }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func resolutionRow(_ title: LocalizedStringKey, dimension: Int) -> some View {
        Button {
            applySettings(dimension: dimension, motion: preferredMotion)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if preferredDimension == dimension { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(preferredDimension == dimension ? .isSelected : [])
    }

    private func applySettings(dimension: Int, motion: ScreenShareMotion) {
        guard let session = screen.status?.sessionID else { return }
        MobileHaptics.buttonTap()
        showingResolution = false
        let tier = ScreenShareResolution(rawValue: dimension)
        Task {
            do {
                try await state.sendAgentPayload(.screenShareRequest(.init(
                    action: .setResolution, sessionID: session, maxDimension: tier?.rawValue,
                    adaptiveResolution: tier == nil, framesPerSecond: Double(motion.rawValue)
                )))
                screen.setQuality(dimension: dimension, motion: motion)
                preferredDimension = dimension
                preferredMotion = motion
            } catch { resolutionError = error.localizedDescription }
        }
    }

    private var controlActions: some View {
        HStack(spacing: 8) {
            Button(showingKeyboard ? "Hide Keyboard" : "Show Keyboard",
                   systemImage: showingKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                MobileHaptics.buttonTap()
                showingKeyboard.toggle()
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            Button {
                sendControlRequest(.releaseControl)
            } label: {
                Label {
                    Text("screen.control.release", tableName: nil, comment: "Button to give up remote control of the Mac.")
                } icon: {
                    Image(systemName: "hand.raised")
                }
            }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .padding(.bottom, 8)
    }

    private func sendControlRequest(_ action: ScreenShareRequestPayload.Action) {
        guard let session = screen.status?.sessionID else { return }
        MobileHaptics.buttonTap()
        let request = ScreenShareRequestPayload(action: action, sessionID: session)
        Task {
            do {
                try await state.sendAgentPayload(.screenShareRequest(request))
            } catch {
                guard screen.status?.sessionID == session else { return }
                MobileHaptics.connectionError()
                screen.actionError = error.localizedDescription
            }
        }
    }
}

private extension ScreenShareResolution {
    var label: LocalizedStringKey {
        switch self {
        case .hd: "720p"
        case .fullHD: "1080p"
        case .quadHD: "1440p"
        case .ultraHD: "4K"
        }
    }
}
