import CryptoKit
import Foundation
import RxCodeCore
@_exported import RxMobileAgentChat
@_exported import RxMobilePairing
@_exported import RxMobileVoice

// MARK: - Payload conformance to BridgePayload

extension Payload: BridgePayload {
    public var iceCandidatesPayload: ICECandidatesPayload? {
        if case .iceCandidates(let value) = self { return value }
        return nil
    }

    public var iceSelectedPayload: ICESelectedPayload? {
        if case .iceSelected(let value) = self { return value }
        return nil
    }
}

// MARK: - Source-compatible typealiases backed by RxMobileBridge

public typealias SyncClient = BridgeSyncClient<Payload>
public typealias RelayClient = BridgeRelayClient<Payload>
public typealias DirectTransport = BridgeDirectTransport<Payload>
public typealias PeerConnectionManager = BridgePeerConnectionManager<Payload>
public typealias PeerManagerHost = BridgePeerManagerHost
public typealias Transport = BridgeTransport
public typealias TransportInbound = RxMobilePairing.TransportInbound<Payload>
public typealias TransportEvent = RxMobilePairing.TransportEvent<Payload>
public typealias EnvelopeCodec = BridgeEnvelopeCodec<Payload>

public typealias AgentRelayEntry = EncryptedAgentRelayEntry<SessionUpdatePayload>
public typealias AgentRelayPage = EncryptedAgentRelayPage<SessionUpdatePayload>

// MARK: - Agent message relay adapter for SessionUpdatePayload

struct AgentMessageRelay: Sendable {
    typealias Event = EncryptedAgentMessageRelay<SessionUpdatePayload>.Event
    typealias Entry = EncryptedAgentMessageRelay<SessionUpdatePayload>.Entry
    typealias Page = EncryptedAgentMessageRelay<SessionUpdatePayload>.Page

    private let underlying: EncryptedAgentMessageRelay<SessionUpdatePayload>

    init(endpoint: URL, identity: DeviceIdentity, peer: Curve25519.KeyAgreement.PublicKey, scope: String) {
        self.underlying = EncryptedAgentMessageRelay(
            endpoint: endpoint,
            identity: identity,
            peer: peer,
            scope: scope,
            validate: Self.valid
        )
    }

    static func endpoint(for relayURL: URL) -> URL? {
        EncryptedAgentMessageRelay<SessionUpdatePayload>.endpoint(for: relayURL)
    }

    func streamCapability() throws -> String {
        try underlying.streamCapability()
    }

    func seal(_ event: Event) throws -> Data {
        try underlying.seal(event)
    }

    func open(_ entry: Entry) throws -> AgentRelayEntry {
        try underlying.open(entry)
    }

    func append(_ event: Event, token: String) async throws {
        try await underlying.append(event, token: token)
    }

    func read(after: String?, token: String) async throws -> AgentRelayPage {
        try await underlying.read(after: after, token: token)
    }

    private static func valid(_ event: Event, scope: String) -> Bool {
        let update = event.update
        guard !scope.isEmpty, update.sessionID == scope, update.agentRelayRevision != nil,
              update.summary == nil, update.previousSessionID == nil, update.fileEditsChanged == nil else { return false }
        switch update.kind {
        case .messageAppended, .messageUpdated:
            return update.message != nil && !event.requiresSnapshot
        case .streamingStarted, .streamingFinished, .statusChanged:
            return update.message == nil
        }
    }
}

public extension BridgeSyncClient where Payload == RxCodeSync.Payload {
    nonisolated var supportsAgentMessageRelay: Bool {
        AgentMessageRelay.endpoint(for: relayURL) != nil
    }

    func appendAgentMessage(
        _ update: SessionUpdatePayload,
        toHex peer: String,
        scope: String,
        eventID: UUID,
        token: String,
        requiresSnapshot: Bool = false
    ) async throws {
        let relay = try agentMessageRelay(peer: peer, scope: scope)
        try await relay.append(.init(id: eventID, update: update, requiresSnapshot: requiresSnapshot), token: token)
    }

    func readAgentMessages(
        fromHex peer: String,
        scope: String,
        after: String?,
        token: String
    ) async throws -> AgentRelayPage {
        let relay = try agentMessageRelay(peer: peer, scope: scope)
        return try await relay.read(after: after, token: token)
    }

    private func agentMessageRelay(peer: String, scope: String) throws -> AgentMessageRelay {
        guard let key = self.peer(forHex: peer) else { throw SyncError.unknownPeer }
        guard let endpoint = AgentMessageRelay.endpoint(for: relayURL) else { throw AgentRelayError.unavailable }
        return AgentMessageRelay(endpoint: endpoint, identity: identity, peer: key, scope: scope)
    }
}

// MARK: - VoiceCallConversation adapter for RxCodeCore.AgentProvider

public extension VoiceCallConversation {
    static func thread(
        projectID: UUID,
        sessionID: String,
        provider: AgentProvider,
        workspaceID: String? = nil
    ) -> Self {
        .thread(projectID: projectID, sessionID: sessionID, provider: provider.rawValue, workspaceID: workspaceID)
    }

    var agentProvider: AgentProvider? {
        guard case let .thread(_, _, provider, _) = self else { return nil }
        return AgentProvider(rawValue: provider)
    }
}
