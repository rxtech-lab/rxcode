import CallKit
import RuntimeProtocol
import RxCodeCore
import RxMobileVoice
import SwiftUI
@preconcurrency import WebRTC
import XCTest
@testable import RxCodeChatKit
@testable import RxCodeMobile

/// Calls to a paired runtime use the same coordinator and screen as calls to a Mac.
@MainActor
final class RuntimeCallHostTests: XCTestCase {
    private final class System: MobileCallReporting {
        weak var coordinator: MobileCallCoordinator?
        var outgoing: [UUID] = []
        var connectedCalls: [UUID] = []
        var ends: [UUID] = []
        func request(_ action: CXCallAction, completion: @escaping @MainActor @Sendable (Error?) -> Void) {
            completion(nil)
            // CallKit reports each accepted request back to the coordinator.
            let id = action.callUUID
            switch action {
            case is CXStartCallAction:
                outgoing.append(id)
                coordinator?.performStart(id) { [weak self] started in
                    if started { self?.coordinator?.activated(true, id: id) }
                }
            case let mute as CXSetMutedCallAction: _ = coordinator?.setMuted(mute.isMuted, for: id)
            case is CXEndCallAction: coordinator?.performEnd(id)
            default: break
            }
        }
        func reportIncoming(_ id: UUID, title: String, completion: @escaping @MainActor @Sendable (Error?) -> Void) {
            completion(nil)
        }
        func connecting(_ id: UUID, title: String) {}
        func connected(_ id: UUID) { connectedCalls.append(id) }
        func ended(_ id: UUID, reason: VoiceCallEndReason) { ends.append(id) }
    }

    private final class Audio: MobileCallAudio {
        var isOnSpeaker = false
        var sessionConfigured: (() -> Void)?
        func apply(_ route: MobileCallAudioRoute) async throws { isOnSpeaker = route == .speaker }
        func permission() async -> Bool { true }
        func prepare() throws {}
        func enable(_ active: Bool) {}
    }

    private final class Tone: MobileConnectionTone {
        func playConnected() {}
        func start() {}
        func stop() {}
    }

    private final class Peer: RuntimeCallPeer {
        let changed: @MainActor (RTCPeerConnectionState) -> Void
        var answer: String?
        var sending = false
        var closed = false
        init(_ changed: @escaping @MainActor (RTCPeerConnectionState) -> Void) { self.changed = changed }
        func offer() async throws -> String { "offer" }
        func accept(answer: String) async throws {
            self.answer = answer
            changed(.connected)
        }
        func setSending(_ enabled: Bool) { sending = enabled }
        func close() { closed = true }
    }

    /// The runtime's side of the call.
    private final class Runtime {
        var phase = RuntimeRun.Phase.running
        var failure: String?
        var offers: [RuntimeCallOffer] = []
        var ended: [UUID] = []
        var turns: [RuntimeRun] = []
        var error: Error?

        func handle(_ command: RuntimeCommand) throws -> RuntimeReply {
            if let error { throw error }
            guard case .call(let request) = command else { throw RuntimeFailure("Unexpected request") }
            var reply = RuntimeReply()
            switch request {
            case .start(let offer):
                offers.append(offer)
                var run = RuntimeRun(submission: .init(id: offer.id, agent: offer.agent, provider: .codex, prompt: ""))
                run.voiceCall = true
                reply.runs = [run]
                reply.call = .init(id: offer.id, phase: .accepted, answer: nil, failure: nil)
            case .poll(let id):
                reply.call = .init(id: id, phase: phase, answer: "answer", failure: failure)
            case .end(let id):
                ended.append(id)
                reply.call = .init(id: id, phase: .interrupted, answer: nil, failure: nil)
            }
            return reply
        }
    }

    private struct Fixture {
        let app: MobileAppState
        let phone: MobileCallCoordinator
        let host: RuntimeCallHost
        let system: System
        let runtime: Runtime
        let contact: RemoteAgentContact
        let peer: () -> Peer?
    }

    private func dial(_ runtime: Runtime = Runtime()) -> Fixture {
        let app = MobileAppState()
        app.isPaired = false
        let status = RuntimeStatus(name: "Build Server", system: "Linux", architecture: "arm64", version: "test",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: [.codex],
            permissions: Set(RuntimePermission.allCases), lingers: nil, capabilities: Set(RuntimeCapability.allCases))
        var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
        agent.petLookId = MobilePetPreset.cat.rawValue
        let contact = RemoteAgentContact(machine: .init(id: "linux", direct: nil, relay: nil, name: status.name),
                                         agent: agent, status: status, isConnected: true)
        var peer: Peer?
        let host = RuntimeCallHost(patience: .milliseconds(100)) {
            let made = Peer($0)
            peer = made
            return made
        }
        let system = System()
        let phone = MobileCallCoordinator(system: system, audio: Audio(), tone: Tone()) { _, _ in
            XCTFail("A runtime call reached the Mac relay")
        }
        phone.bind(app, runtimes: host, notificationCenter: NotificationCenter())
        host.dial(RemoteAgentCall(contact: contact, parent: nil, request: { try runtime.handle($0) },
                                  started: { runtime.turns.append($0) }), on: phone)
        return Fixture(app: app, phone: phone, host: host, system: system, runtime: runtime,
                       contact: contact, peer: { peer })
    }

    private func wait(_ reason: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out: \(reason)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func connect(_ call: Fixture) async throws -> UUID {
        let id = try XCTUnwrap(call.phone.current?.invitation?.id)
        XCTAssertEqual(call.system.outgoing, [id])
        XCTAssertTrue(call.phone.showing)
        try await wait("connection") { call.system.connectedCalls == [id] }
        return id
    }

    func testCallConnectsMutesAndHangsUpThroughTheSharedScreen() async throws {
        let call = dial()
        let id = try await connect(call)
        XCTAssertEqual(call.runtime.offers.map(\.id), [id])
        XCTAssertEqual(call.runtime.offers.first?.sdp, "offer")
        // The host assigns a separate run ID. The submission carries the call ID.
        XCTAssertEqual(call.runtime.turns.map(\.submission.id), [id])
        XCTAssertEqual(call.peer()?.answer, "answer")
        XCTAssertEqual(call.phone.title, "Scout")
        try await wait("microphone") { call.peer()?.sending == true }
        call.phone.requestMute()
        try await wait("mute") { call.peer()?.sending == false }

        try await capture("Runtime voice call", call)

        call.phone.requestEnd()
        try await wait("hang up") { call.runtime.ended == [id] }
        XCTAssertNil(call.phone.current)
        XCTAssertNil(call.phone.failure)
        XCTAssertEqual(call.peer()?.closed, true)
        XCTAssertNil(call.host.call)
    }

    func testRuntimeFailureEndsTheCallWithItsReason() async throws {
        let runtime = Runtime()
        runtime.phase = .failed
        runtime.failure = "Sign in to Codex on Build Server."
        let call = dial(runtime)
        try await wait("failure") { call.phone.failure != nil }
        XCTAssertEqual(call.phone.failure, runtime.failure)
        XCTAssertNil(call.phone.current)
        XCTAssertEqual(call.peer()?.closed, true)
    }

    func testUnreachableRuntimeNamesTheRuntime() async throws {
        let runtime = Runtime()
        runtime.error = URLError(.notConnectedToInternet)
        let call = dial(runtime)
        try await wait("failure") { call.phone.failure != nil }
        XCTAssertTrue(call.phone.failure?.contains("Build Server") == true)
        XCTAssertNil(call.phone.current)
    }

    func testApprovalUncoversTheConversationAndRemoteHangupEndsTheCall() async throws {
        let call = dial()
        _ = try await connect(call)
        call.runtime.phase = .waiting
        try await wait("approval") { !call.phone.showing }
        XCTAssertNotNil(call.phone.current)
        call.runtime.phase = .completed
        try await wait("remote hangup") { call.phone.current == nil }
        XCTAssertNil(call.phone.failure)
    }

    /// Codex answers a complete offer. A local connection stands in for it here.
    func testOfferIsCompleteAndConnectsToAnAnsweringPeer() async throws {
        var states: [RTCPeerConnectionState] = []
        let phone = try CodexCallPeer { states.append($0) }
        defer { phone.close() }
        let offer = try await phone.offer()
        XCTAssertTrue(offer.contains("m=audio"))
        XCTAssertTrue(offer.contains("m=application"))
        XCTAssertTrue(offer.contains("a=candidate"))

        let factory = RTCPeerConnectionFactory()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let provider = try XCTUnwrap(factory.peerConnection(with: config, constraints: constraints, delegate: nil))
        defer { provider.close() }
        try await provider.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
        let answer: RTCSessionDescription = try await withCheckedThrowingContinuation { continuation in
            provider.answer(for: constraints) { @Sendable sdp, error in
                if let sdp { continuation.resume(returning: sdp) }
                else { continuation.resume(throwing: error ?? URLError(.unknown)) }
            }
        }
        try await provider.setLocalDescription(answer)
        try await wait("candidates") { provider.iceGatheringState == .complete }
        try await phone.accept(answer: XCTUnwrap(provider.localDescription).sdp)
        try await wait("audio connection") { states.contains(.connected) }
    }

    private func capture(_ name: String, _ call: Fixture) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            MobileVoiceCallView(calls: call.phone, runtimes: call.host).environmentObject(call.app))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(900))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
