import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Sent only over the paired management channel. Never included in RuntimeReply.
public struct RuntimeMCPCredentials: Codable, Sendable {
    public var headers: [String: String] = [:]
    public var environment: [String: String] = [:]
    public var query: [String: String] = [:]
    public var arguments: [String] = []
    public var expiresAt: Date?
    public var refreshToken: String?
    public var tokenEndpoint: URL?
    public var clientID: String?

    public init() {}

    package func validate(for item: RuntimeResource) throws {
        let invalid = RuntimeFailure("Invalid MCP credentials.")
        guard try JSONEncoder().encode(self).count <= 65_536,
              (Array(headers.values) + Array(query.values) + Array(environment.values) + arguments)
                .allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }),
              headers.keys.allSatisfy({
                  $0.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil &&
                  !["host", "content-length", "connection", "transfer-encoding"].contains($0.lowercased())
              }),
              environment.keys.allSatisfy({
                  $0.range(of: #"^[A-Za-z_][A-Za-z_0-9]*$"#, options: .regularExpression) != nil
              }) else { throw invalid }
        if (item.mcpTransport ?? .stdio) == .stdio {
            guard headers.isEmpty, query.isEmpty, refreshToken == nil else { throw invalid }
        } else {
            guard arguments.isEmpty, environment.isEmpty else { throw invalid }
        }
        if let tokenEndpoint {
            guard tokenEndpoint.scheme == "https", tokenEndpoint.host != nil,
                  tokenEndpoint.user == nil, tokenEndpoint.password == nil else { throw invalid }
        }
    }
}

extension RuntimeIdentity {
    private var mcpKey: SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: privateBytes),
            salt: Data("flowcy-runtime".utf8), info: Data("mcp-credentials/v1".utf8), outputByteCount: 32)
    }

    package func protect(_ credentials: RuntimeMCPCredentials, for item: RuntimeResource) throws -> Data {
        try credentials.validate(for: item)
        return try ChaChaPoly.seal(JSONEncoder().encode(credentials), using: mcpKey,
            authenticating: item.connectionContext).combined
    }

    package func credentials(_ data: Data, for item: RuntimeResource) throws -> RuntimeMCPCredentials {
        let bytes = try ChaChaPoly.open(.init(combined: data), using: mcpKey, authenticating: item.connectionContext)
        return try JSONDecoder().decode(RuntimeMCPCredentials.self, from: bytes)
    }
}

private extension RuntimeResource {
    var connectionContext: Data {
        Data([id.uuidString, name, (mcpTransport ?? .stdio).rawValue, content].joined(separator: "\0").utf8)
    }
}
