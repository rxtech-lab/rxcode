import CryptoKit
import Foundation
import Network
import Testing
@testable import RxCodeSync

private actor RecoveryHost: PeerManagerHost {
    func dial(_ endpoint: NWEndpoint, priority: Int, pathKind: ConnectionPathKind, for manager: PeerConnectionManager) async {}
    func localDirectCandidates() async -> [ICECandidate] { [] }
}

/// Counts how often the manager gathers candidates to offer them.
private actor OfferCountingHost: PeerManagerHost {
    private(set) var offerCount = 0
    func dial(_ endpoint: NWEndpoint, priority: Int, pathKind: ConnectionPathKind, for manager: PeerConnectionManager) async {}
    func localDirectCandidates() async -> [ICECandidate] {
        offerCount += 1
        return [ICECandidate(kind: .lanInterface, host: "192.168.1.2", port: 4000)]
    }
}

@Suite("Peer connection recovery")
struct PeerConnectionRecoveryTests {
    @Test("Wake reopens a relay on the same network and leaves stopped clients alone")
    func recoverRelayAfterWake() async {
        let local = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let client = SyncClient(identity: local, relayURL: URL(string: "ws://127.0.0.1:1")!)
        let events = await client.events()
        await client.start()
        await client.recoverAfterWake()
        await client.stop()
        await client.recoverAfterWake()
        // A second explicit disconnect delimits the events after the first stop.
        await client.stop()

        var attempts = [0]
        for await event in events {
            switch event {
            case .stateChanged(.connecting):
                attempts[attempts.count - 1] += 1
            case .stateChanged(.disconnected):
                if attempts.count == 2 {
                    #expect(attempts == [2, 0])
                    return
                }
                attempts.append(0)
            default:
                continue
            }
        }
        Issue.record("Missing disconnect events")
    }

    @Test("A peer offer is answered with our candidates once per peer session")
    func offerAnsweredOncePerSession() async throws {
        let local = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let remote = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(hexString: remote.publicKeyHex)!)
        let relay = RelayClient(identity: local, relayURL: URL(string: "ws://localhost:1")!)
        let host = OfferCountingHost()
        let manager = PeerConnectionManager(peerHex: remote.publicKeyHex, peerKey: key, identity: local, relay: relay, host: host)

        let session = UUID()
        let offer = Payload.iceCandidates(ICECandidatesPayload(sessionID: session, candidates: []))
        await manager.handleRelayICE(offer)
        await manager.handleRelayICE(offer)
        #expect(await host.offerCount == 1)

        // A new peer session (e.g. it changed networks) is answered again.
        await manager.handleRelayICE(.iceCandidates(ICECandidatesPayload(sessionID: UUID(), candidates: [])))
        #expect(await host.offerCount == 2)
        await manager.teardown()
    }

    @Test("Network change drops LAN and ignores late handshake from old probe")
    func networkChangeDropsStaleLAN() async throws {
        let local = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let remote = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(hexString: remote.publicKeyHex)!)
        let relay = RelayClient(identity: local, relayURL: URL(string: "ws://localhost:1")!)
        let host = RecoveryHost()
        let manager = PeerConnectionManager(peerHex: remote.publicKeyHex, peerKey: key, identity: local, relay: relay, host: host)
        let transport = DirectTransport(outboundTo: .hostPort(host: "127.0.0.1", port: 1), identity: local, expectedPeer: key)
        let handshake = TransportEvent.inbound(TransportInbound(
            from: key, fromHex: remote.publicKeyHex,
            payload: .iceSelected(ICESelectedPayload(sessionID: UUID(), echo: true))
        ))
        await manager.registerProbe(transport, pathKind: .directLAN)
        await manager.handleDirectEvent(handshake, from: transport)
        #expect(await manager.currentPath == .directLAN)
        await manager.networkChanged()
        #expect(await manager.currentPath == .relay)
        await manager.handleDirectEvent(handshake, from: transport)
        #expect(await manager.currentPath == .relay)
        await manager.teardown()
    }

    @Test("Path change events fire only on real transitions")
    func pathChangedOnlyOnTransitions() async throws {
        let local = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let remote = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(hexString: remote.publicKeyHex)!)
        let relay = RelayClient(identity: local, relayURL: URL(string: "ws://localhost:1")!)
        let manager = PeerConnectionManager(peerHex: remote.publicKeyHex, peerKey: key, identity: local, relay: relay, host: RecoveryHost())
        let events = await manager.events()

        // Already on the relay: repeated network changes must stay silent,
        // otherwise every NWPathMonitor callback triggers a full re-sync.
        await manager.networkChanged()
        await manager.networkChanged()

        let transport = DirectTransport(outboundTo: .hostPort(host: "127.0.0.1", port: 1), identity: local, expectedPeer: key)
        await manager.registerProbe(transport, pathKind: .directLAN)
        await manager.handleDirectEvent(.inbound(TransportInbound(
            from: key, fromHex: remote.publicKeyHex,
            payload: .iceSelected(ICESelectedPayload(sessionID: UUID(), echo: true))
        )), from: transport)
        await manager.networkChanged()
        await manager.networkChanged()
        await manager.teardown()

        var paths: [ConnectionPathKind] = []
        for await event in events {
            if case .pathChanged(_, let path, _) = event { paths.append(path) }
            if paths.count == 2 { break }
        }
        #expect(paths == [.directLAN, .relay])
    }

    private static func makePromotedManager() async throws -> (PeerConnectionManager, DeviceIdentity, DeviceIdentity, Curve25519.KeyAgreement.PublicKey) {
        let local = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let remote = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        let key = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(hexString: remote.publicKeyHex)!)
        let relay = RelayClient(identity: local, relayURL: URL(string: "ws://localhost:1")!)
        let manager = PeerConnectionManager(peerHex: remote.publicKeyHex, peerKey: key, identity: local, relay: relay, host: RecoveryHost())
        let transport = DirectTransport(outboundTo: .hostPort(host: "127.0.0.1", port: 1), identity: local, expectedPeer: key)
        await manager.registerProbe(transport, pathKind: .directLAN)
        await manager.handleDirectEvent(.inbound(TransportInbound(
            from: key, fromHex: remote.publicKeyHex,
            payload: .iceSelected(ICESelectedPayload(sessionID: UUID(), echo: true))
        )), from: transport)
        return (manager, local, remote, key)
    }

    @Test("Relay traffic right after promotion keeps the direct link")
    func relayTrafficWithinGraceKeepsLink() async throws {
        let (manager, _, _, _) = try await Self.makePromotedManager()
        #expect(await manager.currentPath == .directLAN)
        await manager.peerUsedRelay(now: Date())
        #expect(await manager.currentPath == .directLAN)
        await manager.teardown()
    }

    @Test("An unanswered request can abandon a half-open direct path even during promotion grace")
    func stalledDirectPath() async throws {
        let (manager, _, _, _) = try await Self.makePromotedManager()
        #expect(await manager.currentPath == .directLAN)
        await manager.fallBackToRelay()
        await manager.fallBackToRelay()
        #expect(await manager.currentPath == .relay)
        await manager.teardown()
    }

    @Test("Delayed relay traffic and candidate offers verify the direct connection before fallback",
          arguments: [false, true])
    func relayTrafficVerifiesLink(candidateOffer: Bool) async throws {
        let (manager, _, _, _) = try await Self.makePromotedManager()
        let later = Date().addingTimeInterval(PeerConnectionManager.staleLinkGracePeriod + 1)
        if candidateOffer {
            await manager.handleRelayICE(.iceCandidates(ICECandidatesPayload(sessionID: UUID(), candidates: [])), now: later)
        } else {
            await manager.peerUsedRelay(now: later)
        }
        #expect(await manager.currentPath == .directLAN)
        // No live peer backs this test transport. The unanswered probe must time out.
        for _ in 0..<100 {
            if await manager.currentPath == .relay { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await manager.currentPath == .relay)
        await manager.teardown()
    }

    @Test("New inbound link from the peer replaces a stale one, but not a fresh one")
    func inboundLinkReplacesOnlyStaleLink() async throws {
        let (manager, local, _, _) = try await Self.makePromotedManager()
        let inbound = DirectTransport(
            adopting: NWConnection(host: "127.0.0.1", port: 1, using: .tcp),
            identity: local
        )
        #expect(await manager.beginAdoptIfIdle(inbound, now: Date()) == false)
        #expect(await manager.currentPath == .directLAN)
        let later = Date().addingTimeInterval(PeerConnectionManager.staleLinkGracePeriod + 1)
        #expect(await manager.beginAdoptIfIdle(inbound, now: later) == true)
        #expect(await manager.currentPath == .relay)
        await manager.teardown()
    }
}
