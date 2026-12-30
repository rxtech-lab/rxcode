import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

public struct RuntimeDistribution: Sendable {
    public struct Artifact: Codable, Sendable {
        public let os: String
        public let architecture: String
        public let url: URL
        public let bytes: Int
        public let sha256: String

        public func validate(_ data: Data) throws {
            guard bytes == data.count, data.runtimeDigest == sha256 else {
                throw RuntimeFailure("Runtime archive verification failed")
            }
        }
    }

    private struct Manifest: Decodable {
        let version: String
        let keyID: String
        let channel: String
        let tag: String
        let minimumProtocol: Int
        let artifacts: [Artifact]
    }

    // Maintain overlapping pins during rotation. Never learn keys from a release.
    // Each preview key signs only the release named in its ID.
    private static let previewPrefix = "runtime-preview-"
    public static let trusted: [String: Data] = [
        previewPrefix + "0.1.0": Data(base64Encoded: "X6Fo+Jb2ArBeQxs5G+MEctFpMygahZDeTMNT/ezkOYA=")!,
        previewPrefix + "0.1.1": Data(base64Encoded: "dL+Rzs4OxRWKCPQEUlADFuQ4oHqu+iU7oeBirOfn/ac=")!,
        previewPrefix + "0.1.2": Data(base64Encoded: "e6VqRuwi8iIA4fgsXYqdmQENCvXqQfooAtbdbKFLtW4=")!,
        previewPrefix + "0.1.3": Data(base64Encoded: "ATW6RcJGgoMJazS2KBgFD5SK9x/ZsJRAGKkh3S+gdX4=")!,
        previewPrefix + "0.1.4": Data(base64Encoded: "j5gtnuGYYSQGuxAavNkARWIJu+9ZcDx116WFqp+QtOE=")!,
        previewPrefix + "0.1.5": Data(base64Encoded: "IItqKQPu1iF7SHADSotI3I0LETZGLz42VtholER420o=")!,
        previewPrefix + "0.1.6": Data(base64Encoded: "KSs0R533MwezC+MdQqH11MEgVNv65kkXwTJzyxJx9+E=")!,
        previewPrefix + "0.1.7": Data(base64Encoded: "hlLzYOlrKay8P0l8uc+usXUjcvIAivW9gaVFLq8H3k0=")!,
        previewPrefix + "0.1.8": Data(base64Encoded: "GB5QzJL3s9hm+erXhabgtAxZSYCWfBAx+p7PfExM0IA=")!,
    ]
    /// The preview that clients install by default.
    public static let preview = "0.1.8"
    public static var hasStableKey: Bool { trusted.keys.contains { !$0.hasPrefix(previewPrefix) } }
    public static let releases = "https://github.com/rxtech-lab/rxcode/releases/download/"
    public let artifact: Artifact
    public let version: String

    public init(
        manifest: Data, signature: Data, architecture: String, channel: String, current: String? = nil,
        failed: Set<String> = [], keys: [String: Data] = Self.trusted
    ) throws {
        let invalid = RuntimeFailure("Untrusted or incompatible runtime release")
        guard manifest.count < 64_000, signature.count == 64 else { throw invalid }
        let decoded = try JSONDecoder().decode(Manifest.self, from: manifest)
        if decoded.keyID.hasPrefix(Self.previewPrefix) {
            guard channel == "preview",
                decoded.tag == "runtime-v" + decoded.keyID.dropFirst(Self.previewPrefix.count)
            else { throw invalid }
        }
        guard let pin = keys[decoded.keyID],
            try Curve25519.Signing.PublicKey(rawRepresentation: pin).isValidSignature(
                signature, for: manifest),
            decoded.channel == channel, decoded.minimumProtocol == 1, !decoded.keyID.isEmpty,
            decoded.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
            !failed.contains(decoded.version),
            ["v", "runtime-v"].contains(where: { $0 + decoded.version == decoded.tag }),
            ["arm64", "x86_64"].contains(architecture)
        else { throw invalid }
        if let current {
            let installed = current.split(separator: ".").compactMap { Int($0) }
            let candidate = decoded.version.split(separator: ".").compactMap { Int($0) }
            guard installed.count == 3, candidate.count == 3,
                installed.lexicographicallyPrecedes(candidate)
            else { throw invalid }
        }
        let expected =
            Self.releases + decoded.tag + "/rxcode-runtime-" + decoded.version + "-linux-" + architecture
            + ".tar.gz"
        guard
            let match = decoded.artifacts.first(where: {
                $0.architecture == architecture && $0.os == "linux"
            })
        else {
            throw RuntimeFailure(
                "Runtime \(decoded.version) has no build for this server's processor (\(architecture)).")
        }
        guard match.url.absoluteString == expected, match.bytes > 0, match.bytes < 512_000_000
        else { throw invalid }
        artifact = match
        version = decoded.version
    }
}
