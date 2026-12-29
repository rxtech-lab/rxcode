import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import RxMobileVoice

@MainActor
final class MobileAgentConnectionTone: MobileConnectionTone {
    private let underlying = MobileSoundConnectionTone(
        connectingURL: AgentConnectionSound.url,
        connectedURL: AgentConnectionSound.connectedURL
    )

    func startPairing() { underlying.startPairing() }
    func start() { underlying.start() }
    func playConnected() { underlying.playConnected() }
    func stop() { underlying.stop() }
}

extension MobileCallCoordinator {
    static let shared: MobileCallCoordinator = {
        #if DEBUG && targetEnvironment(simulator)
        if UITestSupport.isActive && ProcessInfo.processInfo.arguments.contains("-uitest-call-provider") {
            return MobileCallCoordinator(
                system: SimulatedCallProvider(),
                audio: SimulatedCallAudio(),
                tone: MobileAgentConnectionTone()
            )
        }
        #endif
        return MobileCallCoordinator(
            system: MobileCallSystem(),
            audio: MobileWebRTCAudio(),
            tone: MobileAgentConnectionTone()
        )
    }()

    convenience init(
        system: any MobileCallReporting,
        audio: any MobileCallAudio,
        connectionTimeout: Duration = .seconds(30),
        tone: (any MobileConnectionTone)? = nil,
        transmit: ((Payload, String) async throws -> Void)? = nil
    ) {
        self.init(
            system: system,
            audio: audio,
            connectionTimeout: connectionTimeout,
            tone: tone ?? MobileAgentConnectionTone()
        )
        if let transmit {
            Self.customTransmitters[ObjectIdentifier(self)] = transmit
        }
    }

    private static var customTransmitters: [ObjectIdentifier: (Payload, String) async throws -> Void] = [:]

    func bind(_ app: MobileAppState, runtimes: RuntimeCallHost? = nil,
              notificationCenter: NotificationCenter = .default) {
        let runtimes = runtimes ?? .shared
        let transmitter = Self.customTransmitters[ObjectIdentifier(self)]
        let env = MobileCallEnvironment(
            localPublicKeyHex: { [weak app] in app?.localPublicKeyHex ?? "" },
            pairedHosts: { [weak app] in
                let runtime = [runtimes.pairedHost].compactMap(\.self)
                guard let app else { return runtime }
                let activeID = app.activePairedDesktop?.id
                return runtime + app.pairedDesktops.map { desktop in
                    MobileCallEnvironment.PairedHost(
                        pubkeyHex: desktop.pubkeyHex,
                        voipRegistrationID: desktop.voipRegistrationID,
                        voiceCalls: desktop.voiceCalls,
                        isActive: desktop.id == activeID
                    )
                }
            },
            sendControl: { [weak app] control, host in
                if runtimes.owns(host) { return runtimes.receive(control) }
                let payload = Payload.voiceCall(control)
                if let transmitter {
                    try await transmitter(payload, host)
                } else if let app {
                    try await app.client.send(payload, toHex: host)
                }
            },
            sendMedia: { [weak app] media, host in
                if runtimes.owns(host) { return runtimes.receive(media) }
                let payload = Payload.voiceCallMedia(media)
                if let transmitter {
                    try await transmitter(payload, host)
                } else if let app {
                    try await app.client.send(payload, toHex: host)
                }
            },
            wakeForIncomingCall: { [weak app] host, callID in
                guard let app, let desktop = app.pairedDesktops.first(where: { $0.pubkeyHex == host }) else { return }
                await app.wakeForVoiceCall(from: desktop, id: callID)
            }
        )
        bind(environment: env, notificationCenter: notificationCenter)
    }

    func dial(_ target: VoiceCallTarget, name: String? = nil, desktop: PairedDesktop) {
        dial(target, name: name, hostPubkeyHex: desktop.pubkeyHex)
    }
}
