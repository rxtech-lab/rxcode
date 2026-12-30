import Foundation
import Observation
import RuntimeProtocol
import RxCodeChatKit
import RxMobileVoice
@preconcurrency import WebRTC

/// Stands in for the Mac during a call with an agent on a paired runtime. CallKit,
/// the call screen and audio routing stay with `MobileCallCoordinator`, while audio
/// goes straight from this phone to Codex Realtime.
@MainActor @Observable
final class RuntimeCallHost {
    static let shared = RuntimeCallHost()

    private(set) var call: RemoteAgentCall?
    @ObservationIgnored private weak var coordinator: MobileCallCoordinator?
    @ObservationIgnored private var ledger = VoiceCallLedger()
    @ObservationIgnored private var peer: (any RuntimeCallPeer)?
    @ObservationIgnored private var callID: UUID?
    @ObservationIgnored private var session: Task<Void, Never>?
    @ObservationIgnored private var capture: Task<Void, Never>?
    /// How long to retry an unreachable runtime before giving up on the call.
    @ObservationIgnored private let patience: Duration
    @ObservationIgnored private let makePeer: @MainActor (@escaping @MainActor (RTCPeerConnectionState) -> Void) throws -> any RuntimeCallPeer

    init(patience: Duration = .seconds(20),
         makePeer: @escaping @MainActor (@escaping @MainActor (RTCPeerConnectionState) -> Void) throws -> any RuntimeCallPeer = {
             try CodexCallPeer(changed: $0)
         }) {
        self.patience = patience
        self.makePeer = makePeer
    }

    /// The coordinator only dials hosts it knows about.
    var pairedHost: MobileCallEnvironment.PairedHost? {
        call.map {
            .init(pubkeyHex: $0.contact.machineID,
                  voiceCalls: .init(outgoing: true, incoming: false, echoesReconciliationID: true))
        }
    }

    func owns(_ host: String?) -> Bool { call != nil && call?.contact.machineID == host }

    func dial(_ call: RemoteAgentCall, on coordinator: MobileCallCoordinator) {
        guard coordinator.current == nil else {
            coordinator.showing = true
            return
        }
        close()
        self.coordinator = coordinator
        self.call = call
        let contact = call.contact
        let target = VoiceCallTarget(
            conversation: .thread(projectID: contact.agentID, sessionID: contact.id, provider: "codex",
                                  workspaceID: contact.machineID),
            title: contact.name, agentProfileID: contact.agentID)
        coordinator.dial(target, name: contact.name, hostPubkeyHex: contact.machineID)
        if coordinator.current == nil { self.call = nil }
    }

    // MARK: - Messages that a Mac would receive

    func receive(_ control: VoiceCallControl) {
        guard let call, let coordinator else { return }
        switch control {
        case .dial(let invite):
            guard ledger.invite(invite) != nil, let endpoint = invite.endpoints.first,
                  let state = ledger.apply(.answer, id: invite.id, from: endpoint) else { return }
            callID = invite.id
            coordinator.receive(.state(state), from: invite.host)
        case .action(let id, .reconcile, let request):
            guard let state = ledger.state(for: id) else { return }
            coordinator.receive(.state(state.replying(to: request)), from: call.contact.machineID)
        case .action(let id, .end, _), .action(let id, .decline, _):
            guard callID == id else {
                if callID == nil { self.call = nil }
                return
            }
            // The shared message for a connection timeout names a Mac.
            if session != nil, !coordinator.hasConnected, coordinator.failure != nil {
                coordinator.failure = connectionFailure(call)
            }
            ledger.finish(id, reason: .hungUp)
            close()
            Task { try? await call.end(id) }
        case .action, .state, .unavailable: break
        }
    }

    /// The coordinator is ready for audio. It can repeat this after an interruption.
    func receive(_ media: VoiceCallMedia) {
        guard case .ready = media.signal, media.id == callID, session == nil, let call else { return }
        let id = media.id
        session = Task { await connect(call, id: id) }
    }

    // MARK: - Session

    private func connect(_ call: RemoteAgentCall, id: UUID) async {
        do {
            let peer = try makePeer { [weak self] state in self?.changed(state, id: id) }
            self.peer = peer
            followCapture(id)
            let sdp = try await peer.offer()
            try Task.checkCancellation()
            _ = try await call.start(id, sdp: sdp)
            try await follow(call, id: id, peer: peer)
        } catch {
            guard !Task.isCancelled else { return }
            let message = error is RuntimeFailure ? error.localizedDescription : connectionFailure(call)
            finish(id, failure: message)
        }
    }

    /// Codex answers through the runtime. Later polls notice a hangup on that side and
    /// keep the runtime from ending an abandoned call.
    private func follow(_ call: RemoteAgentCall, id: UUID, peer: any RuntimeCallPeer) async throws {
        var answered = false
        var wasWaiting = false
        var lastContact = ContinuousClock.now
        while !Task.isCancelled {
            do {
                let state = try await call.poll(id)
                try Task.checkCancellation()
                lastContact = .now
                guard state.phase.active else {
                    finish(id, failure: state.phase == .failed ? state.failure ?? connectionFailure(call) : nil)
                    return
                }
                if !answered, let sdp = state.answer {
                    answered = true
                    try await peer.accept(answer: sdp)
                }
                let isWaiting = state.phase == .waiting
                // Approvals appear in the conversation behind the call screen.
                if isWaiting && !wasWaiting { coordinator?.showing = false }
                wasWaiting = isWaiting
            } catch let error as URLError {
                guard lastContact.duration(to: .now) < patience else { throw error }
            }
            try await Task.sleep(for: .milliseconds(answered ? 1500 : 250))
        }
    }

    /// CallKit decides when the microphone may be used.
    private func followCapture(_ id: UUID) {
        capture = Task { [weak self, weak coordinator] in
            for await sending in Observations({ coordinator?.ioEnabled == true && coordinator?.muted == false }) {
                guard !Task.isCancelled, let self, callID == id else { return }
                peer?.setSending(sending)
            }
        }
    }

    private func changed(_ state: RTCPeerConnectionState, id: UUID) {
        guard callID == id, let call else { return }
        switch state {
        case .connected: coordinator?.mediaConnected(id)
        case .disconnected: coordinator?.mediaDisconnected(id)
        case .failed, .closed:
            finish(id, failure: connectionFailure(call))
            Task { try? await call.end(id) }
        default: break
        }
    }

    private func finish(_ id: UUID, failure: String?) {
        guard callID == id, let host = call?.contact.machineID else { return }
        let state = ledger.finish(id, reason: failure == nil ? .hungUp : .failed)
        if let state { coordinator?.receive(.state(state), from: host) }
        if let failure { coordinator?.failure = failure }
        close()
    }

    private func close() {
        session?.cancel()
        session = nil
        capture?.cancel()
        capture = nil
        peer?.close()
        peer = nil
        callID = nil
        call = nil
    }

    private func connectionFailure(_ call: RemoteAgentCall) -> String {
        String(localized: "The call could not connect through \(call.contact.machineName). Check its connection and that Codex is signed in there.")
    }
}

@MainActor
protocol RuntimeCallPeer: AnyObject {
    func offer() async throws -> String
    func accept(answer: String) async throws
    func setSending(_ enabled: Bool)
    func close()
}

/// Codex Realtime only answers offers, unlike a Mac, which makes them.
@MainActor
final class CodexCallPeer: NSObject, RuntimeCallPeer, RTCPeerConnectionDelegate {
    private static let ssl: Void = { _ = RTCInitializeSSL() }()
    private let factory: RTCPeerConnectionFactory
    private let changed: @MainActor (RTCPeerConnectionState) -> Void
    private var connection: RTCPeerConnection?
    private var track: RTCAudioTrack?
    private var events: RTCDataChannel?

    init(changed: @escaping @MainActor (RTCPeerConnectionState) -> Void) throws {
        _ = Self.ssl
        factory = RTCPeerConnectionFactory()
        self.changed = changed
        super.init()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw PairedVoicePeer.PeerError.unavailable
        }
        connection = peer
        let audio = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "voice")
        audio.isEnabled = false
        track = audio
        guard peer.add(audio, streamIds: ["call"]) != nil else {
            close()
            throw PairedVoicePeer.PeerError.unavailable
        }
        // Codex requires this channel in the offer, although the runtime handles its events.
        events = peer.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
    }

    /// The answer carries every remote candidate, so the offer must also be complete.
    func offer() async throws -> String {
        guard let peer = connection else { throw PairedVoicePeer.PeerError.unavailable }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let description: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            peer.offer(for: constraints) { @Sendable sdp, error in
                if let sdp { continuation.resume(returning: sdp) }
                else { continuation.resume(throwing: error ?? PairedVoicePeer.PeerError.invalidDescription) }
            }
        }
        try await peer.setLocalDescription(description)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while peer.iceGatheringState != .complete, .now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard connection === peer, let sdp = peer.localDescription?.sdp else {
            throw PairedVoicePeer.PeerError.invalidDescription
        }
        return sdp
    }

    func accept(answer: String) async throws {
        guard let peer = connection else { return }
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer))
    }

    func setSending(_ enabled: Bool) { track?.isEnabled = enabled }

    func close() {
        track?.isEnabled = false
        track = nil
        events?.close()
        events = nil
        let old = connection
        connection = nil
        old?.delegate = nil
        old?.close()
    }

    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
        Task { @MainActor [weak self] in if let self, connection === peer { changed(state) } }
    }
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
