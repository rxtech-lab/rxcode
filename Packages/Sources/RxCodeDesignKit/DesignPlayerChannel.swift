import CryptoKit
import Foundation
import RxCodeCore

/// Studio and Design Player can both access the simulator app's sandbox. Keep
/// service traffic out of the design document and URL. Only public keys and
/// encrypted, request-specific messages cross this transient directory.
public actor DesignPlayerChannel {
    private let directory: URL
    private let launch: DesignPlayerRequest
    private let documents: URL
    private let key = Curve25519.KeyAgreement.PrivateKey()
    private var shared: SymmetricKey?
    private var sequence: UInt64 = 0

    public init(_ launch: DesignPlayerRequest, documents: URL) {
        self.launch = launch
        self.documents = documents
        self.directory = documents.deletingLastPathComponent()
            .appending(path: "tmp/studio-\(launch.request)", directoryHint: .isDirectory)
    }

    private func file(_ name: String) -> URL { directory.appending(path: name) }

    private func prepare(host: Bool) async throws -> SymmetricKey {
        if let shared { return shared }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try key.publicKey.rawRepresentation.write(to: file(host ? "host" : "player"), options: .atomic)
        let data = try await read(file(host ? "player" : "host"))
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
        let secret = try key.sharedSecretFromKeyAgreement(with: peer)
        let derived = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(launch.request.uuidString.utf8),
                                                     sharedInfo: Data("Design Player".utf8), outputByteCount: 32)
        shared = derived
        return derived
    }

    private func read(_ url: URL) async throws -> Data {
        for _ in 0..<400 {
            try Task.checkCancellation()
            if let data = try? Data(contentsOf: url) {
                try FileManager.default.removeItem(at: url)
                return data
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw DesignFormatError("Studio disconnected. Reconnect the simulator.")
    }

    public func call(_ body: Data) async throws -> Data {
        let secret = try await prepare(host: false)
        sequence += 1
        let name = String(sequence)
        let sealed = try ChaChaPoly.seal(body, using: secret, authenticating: Data(name.utf8))
        try sealed.combined.write(to: file(name), options: .atomic)
        let reply = try await read(file(name + ".reply"))
        return try ChaChaPoly.open(.init(combined: reply), using: secret, authenticating: Data((name + ".reply").utf8))
    }

    public func serve(_ handle: @Sendable (Data) async throws -> Data) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let secret = try await prepare(host: true)
        while !Task.isCancelled {
            let name = String(sequence + 1)
            if FileManager.default.fileExists(atPath: file(name).path) {
                let packet = try await read(file(name))
                let body = try ChaChaPoly.open(.init(combined: packet), using: secret, authenticating: Data(name.utf8))
                let display = try JSONDecoder().decode(DesignPlayerRequest.Display.self,
                    from: Data(contentsOf: DesignPlayerRequest.displayFile(in: documents)))
                guard display.loaded == launch else { return }
                try Task.checkCancellation()
                let response = try await handle(body)
                let result = try ChaChaPoly.seal(response, using: secret, authenticating: Data((name + ".reply").utf8))
                try result.combined.write(to: file(name + ".reply"), options: .atomic)
                sequence += 1
            } else {
                try await Task.sleep(for: .milliseconds(90))
            }
        }
    }
}
