import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

extension Data {
    public var runtimeHex: String { map { String(format: "%02x", $0) }.joined() }
    init(publicKey: String) throws {
        guard publicKey.utf8.count == 64, publicKey.allSatisfy(\.isHexDigit) else {
            throw RuntimeFailure("Invalid identity")
        }
        var result = Data()
        var rest = publicKey[...]
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else {
                throw RuntimeFailure("Invalid identity")
            }
            result.append(byte)
            rest = rest.dropFirst(2)
        }
        guard result.runtimeHex == publicKey else { throw RuntimeFailure("Invalid identity") }
        self = result
    }
    public var runtimeDigest: String { Data(SHA256.hash(data: self)).runtimeHex }
}

/// Matches RxMobilePairing's envelope. The encrypted body binds direction,
/// protocol, request ID and destination even when routed by an untrusted relay.
public struct RuntimeEnvelope: Codable, Sendable {
    public let v: Int
    public let to: String
    public let from: String
    let nonce: Data
    let ct: Data
}

public struct RuntimePacket<Body: Codable & Sendable>: Codable, Sendable {
    let protocolVersion: Int
    let sender: String
    let recipient: String
    public let id: UUID
    public let timestamp: Date
    public let body: Body
}

public struct RuntimeIdentity: Sendable {
    public let id: String
    public let privateBytes: Data
    private init(_ key: Curve25519.KeyAgreement.PrivateKey) {
        id = key.publicKey.rawRepresentation.runtimeHex
        privateBytes = key.rawRepresentation
    }
    public init() { self.init(.init()) }
    public init(privateBytes: Data) throws { try self.init(.init(rawRepresentation: privateBytes)) }

    private func session(_ peer: String) throws -> SymmetricKey {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateBytes)
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(publicKey: peer))
        let shared = try key.sharedSecretFromKeyAgreement(with: remote)
        let a = key.publicKey.rawRepresentation
        let b = remote.rawRepresentation
        guard a != b else { throw RuntimeFailure("Invalid peer") }
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: a.lexicographicallyPrecedes(b) ? a + b : b + a,
            sharedInfo: Data("rxcode-sync/v1".utf8), outputByteCount: 32)
    }

    public func seal<T>(_ body: T, to peer: String, request: UUID, now: Date = .now) throws
        -> RuntimeEnvelope where T: Codable & Sendable
    {
        let packet = RuntimePacket(
            protocolVersion: 1, sender: id, recipient: peer, id: request, timestamp: now, body: body)
        let sealed = try ChaChaPoly.seal(JSONEncoder().encode(packet), using: session(peer))
        return .init(
            v: 1, to: peer, from: id, nonce: Data(sealed.nonce), ct: sealed.ciphertext + sealed.tag)
    }

    public func open<T>(_ envelope: RuntimeEnvelope, as type: T.Type, now: Date = .now) throws
        -> RuntimePacket<T> where T: Codable & Sendable
    {
        guard envelope.to == id, envelope.v == 1, envelope.nonce.count == 12,
            envelope.ct.count <= 7_000_000
        else {
            throw RuntimeFailure("Invalid envelope")
        }
        let box = try ChaChaPoly.SealedBox(combined: envelope.nonce + envelope.ct)
        let data = try ChaChaPoly.open(box, using: session(envelope.from))
        let packet = try JSONDecoder().decode(RuntimePacket<T>.self, from: data)
        guard packet.protocolVersion == 1, packet.sender == envelope.from, packet.recipient == id,
            abs(now.timeIntervalSince(packet.timestamp)) < 90
        else { throw RuntimeFailure("Invalid or expired request") }
        return packet
    }
}

public struct RuntimeInvitation: Codable, Sendable {
    // Use the same Universal Link as Mac pairing. Keep the secret in the
    // fragment so it never travels to the website if the app isn't installed.
    private static let prefix = "https://code.rxlab.app/pair#runtime="
    private static let legacyPrefix = "https://www.flowcy.dev/pair/runtime#"

    public let id: UUID
    public let runtime: String
    public let direct: URL?
    public let relay: URL?
    public let expires: Date
    /// Optional label supplied by the inviting Mac, independent of the runtime identity.
    public private(set) var displayName: String?
    private let secret: Data

    public init(runtime: String, direct: URL?, relay: URL?, now: Date = .now) {
        self.id = UUID()
        self.runtime = runtime
        self.direct = direct
        self.relay = relay
        self.expires = now.addingTimeInterval(300)
        secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public func link(displayName: String? = nil) throws -> String {
        var invitation = self
        // Keep the QR code scannable even if the local label is unusually long.
        if let displayName, displayName.utf8.count <= 256 {
            invitation.displayName = displayName
        }
        let token = try JSONEncoder().encode(invitation).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        return Self.prefix + token
    }

    public static func isLink(_ link: String) -> Bool {
        link.utf8.count < 4096 && (link.hasPrefix(prefix) || link.hasPrefix(legacyPrefix))
    }

    public static func parse(_ link: String) throws -> Self {
        guard isLink(link) else { throw RuntimeFailure("Invalid runtime link") }
        let start = link.hasPrefix(prefix) ? prefix.count : legacyPrefix.count
        guard
            let data = Data(
                base64Encoded: link.dropFirst(start).replacingOccurrences(of: "_", with: "/")
                    .replacingOccurrences(of: "-", with: "+"))
        else { throw RuntimeFailure("Invalid runtime link") }
        var invitation = try JSONDecoder().decode(Self.self, from: data)
        if let name = invitation.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) {
            invitation.displayName = name.isEmpty || name.utf8.count > 256 ? nil : name
        }
        _ = try Data(publicKey: invitation.runtime)
        guard invitation.expires > Date(), invitation.secret.count == 32,
            invitation.direct != nil || invitation.relay != nil,
            invitation.direct.map({
                ["http", "https"].contains($0.scheme) && $0.host != nil && $0.user == nil
            }) ?? true,
            invitation.relay.map({ $0.scheme == "wss" && $0.host != nil && $0.user == nil }) ?? true
        else {
            throw RuntimeFailure("Invalid or expired invitation")
        }
        return invitation
    }

    private func transcript(_ device: String, purpose: String) -> Data {
        Data("rxcode/runtime/v1/\(purpose)/\(id.uuidString)/\(runtime)/\(device)".utf8)
    }
    public func proof(for device: String) -> Data {
        Data(
            HMAC<SHA256>.authenticationCode(
                for: transcript(device, purpose: "join"), using: SymmetricKey(data: secret)))
    }
    public func verify(_ proof: Data, device: String, now: Date) -> Bool {
        expires > now
            && HMAC<SHA256>.isValidAuthenticationCode(
                proof, authenticating: transcript(device, purpose: "join"),
                using: SymmetricKey(data: secret))
    }
    public func confirmation(for device: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: transcript(device, purpose: "confirm"), using: SymmetricKey(data: secret))
        return String(
            format: "%06u", mac.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000)
    }
}
