import Foundation
import IOKit.pwr_mgt
import RxCodeCore
import RxCodeSync
import ScreenCaptureKit

@MainActor
protocol ScreenShareTransport: AnyObject {
    func isPairedPeer(_ pubkeyHex: String) -> Bool
    func send(_ payload: RxCodeSync.Payload, toHex hex: String) async
}

extension MobileSyncService: ScreenShareTransport {}

/// A viewer is bound to one authenticated pairing and a fresh session ID.
@MainActor
final class ScreenShareService {
    private let customTransport: (any ScreenShareTransport)?
    private var transport: any ScreenShareTransport { customTransport ?? MobileSyncService.shared }

    init(transport: (any ScreenShareTransport)? = nil) {
        customTransport = transport
    }

    private var peer: String?
    private var viewerID: UUID?
    private var session: UUID?
    private var computerUseStreamID: UUID?
    private var displayID: UInt32?
    private var displays: [ScreenShareDisplay] = []
    private var granted = false
    private var inputSequence: UInt64 = 0
    private var acknowledged: UInt64 = 0
    private var sizing = ScreenShareFrameSizing(request: .init(action: .start))
    private var pendingSample: (seq: UInt64, sent: ContinuousClock.Instant)?
    private var lastContact = Date.distantPast
    private var captureTask: Task<Void, Never>?
    private var inputTask: Task<Void, Never>?
    private var policy = AgentRemoteAccessPolicy()
    private var wakeAssertion = IOPMAssertionID(0)
    private var canWakeScreen: Bool { computerUseStreamID == nil && policy.allowsControl }

    func apply(_ policy: AgentRemoteAccessPolicy) {
        let controlChanged = self.policy.allowsControl != policy.allowsControl
        self.policy = policy
        if !policy.allowsViewing { stop() }
        else if controlChanged {
            if !policy.allowsControl {
                granted = false
                inputTask?.cancel()
            }
            publishState()
        }
    }

    func stop(message: String? = nil) {
        captureTask?.cancel()
        inputTask?.cancel()
        if let peer, let session {
            let state = ScreenShareStatePayload(sessionID: session, status: message == nil ? .stopped : .failed,
                                                message: message, viewerID: viewerID)
            Task { await transport.send(.screenShareState(state), toHex: peer) }
        }
        session = nil
        computerUseStreamID = nil
        viewerID = nil
        peer = nil
        granted = false
    }

    private func publishState(message: String? = nil) {
        guard let peer, let session else { return }
        let state = ScreenShareStatePayload(sessionID: session, status: .active, controlGranted: granted,
                                            canWakeScreen: canWakeScreen, displays: displays, activeDisplayID: displayID,
                                            captureMaxDimension: sizing.maxDimension,
                                            targetFramesPerSecond: sizing.framesPerSecond, message: message, viewerID: viewerID)
        Task { await transport.send(.screenShareState(state), toHex: peer) }
    }

    @discardableResult
    private func refreshDisplays(preferred: UInt32? = nil) -> Bool {
        let available = ComputerControl.displays().map {
            ScreenShareDisplay(id: $0.id, name: $0.name, width: Int($0.frame.width), height: Int($0.frame.height))
        }
        let selected = [preferred, displayID].compactMap { $0 }.first { id in
            available.contains { $0.id == id }
        } ?? available.first?.id
        let changed = displays != available || displayID != selected
        if selected != displayID { inputTask?.cancel() }
        displays = available
        displayID = selected
        return changed
    }

    typealias WindowSource = @MainActor (UUID) -> ComputerUseMonitorWindow?

    func handle(_ request: ScreenShareRequestPayload, from sender: String, window: @escaping WindowSource) async {
        if request.action == .start || request.action == .startComputerUse {
            let preview = request.action == .startComputerUse
            guard policy.allowsViewing, transport.isPairedPeer(sender), peer == nil || peer == sender,
                  preview || ComputerControl.hasScreenRecordingAccess else {
                await transport.send(.screenShareState(.init(sessionID: nil, status: .denied,
                    message: "Enable screen sharing and Screen Recording permission on the Mac, and close any other viewer.",
                    viewerID: request.viewerID)), toHex: sender)
                return
            }
            guard preview == (request.computerUseStreamID != nil),
                  !preview || (request.viewerID != nil && request.computerUseStreamID.flatMap(window) != nil) else {
                await transport.send(.screenShareState(.init(sessionID: nil, status: .denied,
                    message: "This Codex preview has ended.", viewerID: request.viewerID)), toHex: sender)
                return
            }
            // The start or its reply can be lost during a direct-to-relay handoff.
            // Re-send the handshake without replacing capture or resetting input ordering.
            if let viewerID, request.viewerID == viewerID, peer == sender, computerUseStreamID == request.computerUseStreamID {
                lastContact = .now
                publishState()
                return
            }
            stop()
            let id = UUID()
            peer = sender
            viewerID = request.viewerID
            session = id
            displayID = nil
            displays = []
            computerUseStreamID = request.computerUseStreamID
            if !preview { refreshDisplays(preferred: request.displayID) }
            inputSequence = 0
            acknowledged = 0
            pendingSample = nil
            sizing = ScreenShareFrameSizing(request: request)
            lastContact = .now
            if let streamID = computerUseStreamID {
                captureTask = Task { await followComputerUse(sessionID: id, peer: sender, streamID: streamID, window: window) }
            } else {
                captureTask = Task { await capture(sessionID: id, peer: sender) }
            }
            publishState()
            return
        }
        guard peer == sender, let session, request.sessionID == session else { return }
        lastContact = .now
        // A window preview never switches to a display or accepts input.
        switch request.action {
        case .stop: stop()
        case .setResolution:
            sizing = ScreenShareFrameSizing(request: request)
            pendingSample = nil
            publishState()
        case _ where computerUseStreamID != nil:
            if request.viewerID != nil { publishState() }
        case .wakeScreen:
            guard canWakeScreen, transport.isPairedPeer(sender) else { return }
            // Light the physical display once and let macOS apply its normal idle timeout.
            let result = IOPMAssertionDeclareUserActivity(
                "RxCode Wake Screen" as CFString, kIOPMUserActiveLocal, &wakeAssertion
            )
            if result != kIOReturnSuccess {
                publishState(message: "macOS couldn’t wake the display.")
            }
        case .selectDisplay:
            refreshDisplays(preferred: request.displayID)
            publishState()
        case .keepAlive:
            if refreshDisplays() || request.viewerID != nil { publishState() }
        case .requestControl, .releaseControl:
            granted = request.action == .requestControl && policy.allowsControl && ComputerControl.hasAccessibilityAccess()
            if !granted { inputTask?.cancel() }
            publishState()
        default: break
        }
    }

    func acknowledge(_ ack: ScreenFrameAckPayload, from sender: String) {
        guard peer == sender, session == ack.sessionID else { return }
        acknowledged = max(acknowledged, ack.seq)
        if let sample = pendingSample, sample.seq <= ack.seq {
            pendingSample = nil
            recordDelivery(sample.sent.duration(to: .now))
        }
    }

    private func recordDelivery(_ duration: Duration) {
        let previous = sizing.maxDimension
        sizing.recordDelivery(duration)
        if previous != sizing.maxDimension { publishState() }
    }

    private func expireDeliverySample(at tick: ContinuousClock.Instant) {
        if let sample = pendingSample, sample.sent.duration(to: tick) >= .seconds(2) {
            pendingSample = nil
            recordDelivery(sample.sent.duration(to: tick))
        }
    }

    /// Smooth can span a relay round trip without building an unbounded backlog.
    private func canSend(sequence: UInt64, timedOut: Bool) -> Bool {
        let limit: UInt64 = sizing.framesPerSecond == 30 ? 4 : 1
        return sequence - min(sequence, acknowledged) < limit || timedOut
    }

    /// Own the subscription independently of the desktop chat's visibility.
    /// Follow native frames or Codex's inline browser snapshots, never the desktop.
    private func followComputerUse(sessionID: UUID, peer: String, streamID: UUID, window: WindowSource) async {
        var live: ComputerUseLiveWindowStream?
        var subscription: Task<Void, Never>?
        defer { subscription?.cancel() }
        var sequence: UInt64 = 0
        var lastFrame: CGImage?
        var lastDimension = 0
        var lastSent = ContinuousClock.now
        while !Task.isCancelled && session == sessionID {
            let tick = ContinuousClock.now
            guard transport.isPairedPeer(peer), Date.now.timeIntervalSince(lastContact) < 15,
                  let current = window(streamID) else { stop(); return }

            expireDeliverySample(at: tick)
            let fps = sizing.framesPerSecond
            let dimension = sizing.maxDimension
            if live?.target != current.nativeTarget ||
                (live != nil && (live?.maxDimension != dimension || live?.framesPerSecond != fps)) {
                subscription?.cancel()
                live = current.nativeTarget.map {
                    ComputerUseLiveWindowStream(target: $0, maxDimension: dimension, framesPerSecond: fps)
                }
                if let live { subscription = Task { await live.run() } }
            }
            let timedOut = lastSent.duration(to: tick) >= .seconds(2)
            let nativeFrame = live?.frame
            if let frame = nativeFrame ?? current.preview,
               timedOut || lastFrame !== frame || lastDimension != dimension,
               canSend(sequence: sequence, timedOut: timedOut) {
                let snapshot = nativeFrame == nil ? current.snapshotData : nil
                let encoded = await Task.detached(priority: .utility) { () -> ScreenShareCapture.Frame? in
                    let image = snapshot.flatMap { ComputerUseMonitorWindow.thumbnail(from: $0, maxDimension: dimension) } ?? frame
                    guard let jpeg = ComputerControl.encodeJPEG(image, quality: 0.75) else { return nil }
                    return .init(jpeg: jpeg, width: image.width, height: image.height)
                }.value
                guard !Task.isCancelled, session == sessionID else { return }
                guard transport.isPairedPeer(peer), let latest = window(streamID) else { stop(); return }
                if let encoded, latest.id == current.id, latest.nativeTarget == current.nativeTarget,
                   sizing.maxDimension == dimension, sizing.framesPerSecond == fps {
                    sequence += 1
                    lastFrame = frame
                    lastDimension = dimension
                    lastSent = .now
                    if pendingSample == nil { pendingSample = (sequence, lastSent) }
                    await transport.send(.screenFrame(.init(
                        sessionID: sessionID, seq: sequence, displayID: 0, jpeg: encoded.jpeg,
                        width: encoded.width, height: encoded.height
                    )), toHex: peer)
                }
            } else if live?.status == .needsAccess && current.preview == nil {
                stop(message: "Allow Screen Recording for RxCode on the Mac to watch Codex work live.")
                return
            }
            try? await Task.sleep(until: tick + .seconds(1.0 / Double(fps)), clock: .continuous)
        }
    }

    private func capture(sessionID: UUID, peer: String) async {
        var sequence: UInt64 = 0
        var stream: SCStream?
        var source: ScreenShareCapture?
        var activeDisplay: UInt32?
        var activeDimension = 0
        var activeFPS = 0
        var lastSent = ContinuousClock.now
        defer {
            if let stream { Task { try? await stream.stopCapture() } }
        }
        do {
            while !Task.isCancelled && session == sessionID {
                let tick = ContinuousClock.now
                guard transport.isPairedPeer(peer), Date.now.timeIntervalSince(lastContact) < 15 else { stop(); return }
                guard let target = displayID else {
                    // Sleeping displays can disappear from the active list. Keep the session
                    // available for Wake Screen until a keepalive finds a display again.
                    guard canWakeScreen else { throw ComputerControl.ControlError.displayUnavailable }
                    if let previous = stream {
                        stream = nil
                        source = nil
                        activeDisplay = nil
                        try? await previous.stopCapture()
                    }
                    try await Task.sleep(for: .milliseconds(250))
                    continue
                }
                let fps = sizing.framesPerSecond
                let dimension = sizing.maxDimension
                let changed = activeDisplay != target || activeDimension != dimension || activeFPS != fps
                if changed {
                    if let previous = stream {
                        stream = nil
                        try? await previous.stopCapture()
                    }
                    try Task.checkCancellation()
                    let next = ScreenShareCapture(quality: fps == 30 ? 0.65 : 0.48)
                    do {
                        stream = try await next.start(displayID: target, maxDimension: dimension, fps: fps)
                    } catch {
                        guard session == sessionID, !Task.isCancelled else { return }
                        if refreshDisplays() { publishState() }
                        if target != displayID { continue }
                        throw error
                    }
                    source = next
                    activeDisplay = target
                    activeDimension = dimension
                    activeFPS = fps
                    continue
                }

                let timedOut = lastSent.duration(to: tick) >= .seconds(2)
                expireDeliverySample(at: tick)
                if canSend(sequence: sequence, timedOut: timedOut) {
                    let latest: ScreenShareCapture.Frame?
                    do {
                        latest = try source?.latest(resend: timedOut)
                    } catch {
                        if refreshDisplays() { publishState() }
                        if target != displayID { continue }
                        throw error
                    }
                    if let frame = latest {
                        sequence += 1
                        lastSent = tick
                        if pendingSample == nil { pendingSample = (sequence, tick) }
                        await transport.send(.screenFrame(.init(sessionID: sessionID, seq: sequence,
                            displayID: target, jpeg: frame.jpeg, width: frame.width, height: frame.height)), toHex: peer)
                    }
                }
                try await Task.sleep(until: tick + .seconds(1.0 / Double(fps)), clock: .continuous)
            }
        } catch {
            if session == sessionID { stop(message: error.localizedDescription) }
        }
    }

    func input(_ event: RemoteInputPayload, from sender: String) {
        guard granted, peer == sender, session == event.sessionID, event.seq > inputSequence, event.isWellFormed,
              let displayID, event.displayID == nil || event.displayID == displayID else { return }
        inputSequence = event.seq
        let previous = inputTask
        inputTask = Task {
            await previous?.value
            guard !Task.isCancelled, granted, self.displayID == displayID, session == event.sessionID, transport.isPairedPeer(sender) else { return }
            do {
                let display = try await ComputerControl.display(id: displayID)
                guard !Task.isCancelled, granted, self.displayID == displayID, session == event.sessionID else { return }
                let point = ComputerControl.point(fractionX: event.x ?? 0.5, y: event.y ?? 0.5, in: display.frame)
                switch event.kind {
                case .click: try await ComputerControl.click(at: point)
                case .doubleClick: try await ComputerControl.click(at: point, count: 2)
                case .rightClick: try await ComputerControl.click(at: point, button: .right)
                case .move: try ComputerControl.move(to: point)
                case .drag:
                    let end = ComputerControl.point(fractionX: event.toX ?? 0, y: event.toY ?? 0, in: display.frame)
                    try await ComputerControl.drag(from: point, to: end)
                case .scroll: try await ComputerControl.scroll(at: point, dx: Int32(event.deltaX ?? 0), dy: Int32(event.deltaY ?? 0))
                case .text: try await ComputerControl.type(event.text ?? "")
                case .key: try ComputerControl.press(event.key ?? "")
                case .unsupported: break
                }
            } catch { if !Task.isCancelled, self.displayID == displayID, session == event.sessionID { stop(message: error.localizedDescription) } }
        }
    }
}
