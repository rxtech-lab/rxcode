import Foundation
import RuntimeProtocol
import Testing

#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

@Test func signedDistribution() throws {
    let key = Curve25519.Signing.PrivateKey()
    let data = Data("verified".utf8)
    let url = RuntimeDistribution.releases + "runtime-v1.2.3/rxcode-runtime-1.2.3-linux-arm64.tar.gz"
    let manifest = Data(
        """
        {"keyID":"new","version":"1.2.3","tag":"runtime-v1.2.3","minimumProtocol":1,"channel":"stable","artifacts":[
        {"architecture":"arm64","os":"linux","bytes":8,"sha256":"\(data.runtimeDigest)","url":"\(url)"}]}
        """.utf8)
    let signature = try key.signature(for: manifest)
    let keys = [
        "old": Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
        "new": key.publicKey.rawRepresentation,
    ]
    func verify(_ version: String, failed: Set<String> = [], body: Data? = nil) throws
        -> RuntimeDistribution
    {
        try RuntimeDistribution(
            manifest: body ?? manifest, signature: signature, architecture: "arm64", channel: "stable",
            current: version, failed: failed, keys: keys)
    }
    let release = try verify("1.2.2")
    try release.artifact.validate(data)
    #expect(throws: RuntimeFailure.self) { try release.artifact.validate(Data("tampered".utf8)) }
    #expect(throws: RuntimeFailure.self) { try verify("1.2.4") }
    #expect(throws: RuntimeFailure.self) { try verify("1.2.3") }
    #expect(throws: RuntimeFailure.self) { try verify("1.2.2", failed: ["1.2.3"]) }
    #expect(throws: RuntimeFailure.self) { try verify("1.2.2", body: manifest + Data([32])) }
    let missing = #expect(throws: RuntimeFailure.self) {
        try RuntimeDistribution(
            manifest: manifest, signature: signature, architecture: "x86_64", channel: "stable", keys: keys)
    }
    #expect(missing?.message.contains("x86_64") == true)
}

@Test func previewKeyIsScopedToOneRelease() throws {
    var id = "runtime-preview-0.1.0"
    let key = Curve25519.Signing.PrivateKey()
    func verify(_ version: String, _ channel: String) throws -> RuntimeDistribution {
        let tag = "runtime-v" + version
        let url = RuntimeDistribution.releases + tag + "/rxcode-runtime-\(version)-linux-arm64.tar.gz"
        let body = Data("""
            {"keyID":"\(id)","version":"\(version)","tag":"\(tag)","minimumProtocol":1,"channel":"\(channel)",
             "artifacts":[{"architecture":"arm64","os":"linux","bytes":8,"sha256":"abc","url":"\(url)"}]}
            """.utf8)
        return try RuntimeDistribution(
            manifest: body, signature: key.signature(for: body), architecture: "arm64",
            channel: channel, keys: [id: key.publicKey.rawRepresentation])
    }
    #expect(try verify("0.1.0", "preview").version == "0.1.0")
    #expect(throws: RuntimeFailure.self) { try verify("0.1.0", "stable") }
    #expect(throws: RuntimeFailure.self) { try verify("0.1.1", "preview") }
    id = "runtime-preview-0.1.1"
    #expect(try verify("0.1.1", "preview").version == "0.1.1")
    #expect(throws: RuntimeFailure.self) { try verify("0.1.0", "preview") }
    #expect(RuntimeDistribution.trusted["runtime-preview-" + RuntimeDistribution.preview]?.count == 32)
    #expect(!RuntimeDistribution.hasStableKey)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_DISTRIBUTION"] != nil))
func signedPackagePair() throws {
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RXCODE_TEST_DISTRIBUTION"]))
    func read(_ path: String) throws -> Data { try Data(contentsOf: root.appendingPathComponent(path)) }
    let pin = try read("pin")
    let manifest = try read("dist/runtime-manifest.json")
    let signature = try read("dist/runtime-manifest.json.sig")
    for arch in ["arm64", "x86_64"] {
        let release = try RuntimeDistribution(
            manifest: manifest, signature: signature, architecture: arch,
            channel: "preview", keys: ["disposable": pin])
        try release.artifact.validate(read("dist/" + release.artifact.url.lastPathComponent))
        #expect(throws: RuntimeFailure.self) {
            try RuntimeDistribution(
                manifest: manifest, signature: signature, architecture: arch, channel: "preview", keys: [:])
        }
    }
}
