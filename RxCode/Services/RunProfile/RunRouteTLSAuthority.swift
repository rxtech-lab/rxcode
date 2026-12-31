import CryptoKit
import Foundation
import Network
import RxCodeCore
import Security

nonisolated struct LocalTLSIdentity: @unchecked Sendable {
    let secIdentity: sec_identity_t
    let leafDER: Data
    let caDER: Data
    let expiresAt: Date
}

nonisolated enum RunRouteTLSError: LocalizedError, Sendable {
    case invalidHostname(String)
    case identityImportFailed(OSStatus)
    case certificateCreationFailed
    case keychainCommandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidHostname(let host):
            "Invalid local hostname for TLS certificate: \(host)"
        case .identityImportFailed(let status):
            "Couldn’t create in-memory TLS identity (OSStatus \(status))."
        case .certificateCreationFailed:
            "Couldn’t construct local TLS certificate."
        case .keychainCommandFailed(let message):
            message.isEmpty ? "Couldn’t update macOS Keychain trust settings." : message
        }
    }
}

/// Manages Flowcy's local development Root CA and issues per-hostname leaf
/// certificates in memory for `*.localhost` routes without touching the user's
/// Keychain unless they explicitly request system trust.
actor RunRouteTLSAuthority {
    static let shared = RunRouteTLSAuthority(
        directory: AppSupport.bundleScopedURL.appendingPathComponent("run-proxy-ca", isDirectory: true)
    )

    private struct CAState {
        let key: P256.Signing.PrivateKey
        let leafKey: P256.Signing.PrivateKey
        let certDER: Data
        let certificate: SecCertificate
        let subjectNameDER: Data
        let ski: Data
        let notAfter: Date
    }

    private let directory: URL
    private var ca: CAState?
    private var leafCache: [String: LocalTLSIdentity] = [:]
    private let maxCachedLeaves = 64

    init(directory: URL) {
        self.directory = directory
    }

    nonisolated var caCertificateURL: URL {
        directory.appendingPathComponent("ca.cert.pem")
    }

    func ensureCACertificateFile() throws -> URL {
        _ = try ensureCA()
        return caCertificateURL
    }

    func caCertificateDER() throws -> Data {
        try ensureCA().certDER
    }

    func caCertificatePEM() throws -> String {
        Self.pemEncode(try ensureCA().certDER, label: "CERTIFICATE")
    }

    /// Returns SHA-256 base64 SPKI hashes for the local leaf and CA keys, used
    /// by Chrome's `--ignore-certificate-errors-spki-list` flag so the in-app
    /// Chrome engine trusts Flowcy's local proxy certs automatically.
    func chromeSPKIList() -> [String] {
        guard let state = try? ensureCA() else { return [] }
        return [
            Self.spkiHash(for: state.leafKey.publicKey),
            Self.spkiHash(for: state.key.publicKey),
        ]
    }

    /// Returns a cached (or freshly signed) in-memory TLS identity for a single
    /// validated `<label>.localhost` hostname.
    func identity(for hostname: String) throws -> LocalTLSIdentity {
        let normalized = hostname.lowercased()
        guard RunProxyRequest.isValidLocalhostHostname(normalized) else {
            throw RunRouteTLSError.invalidHostname(hostname)
        }
        let state = try ensureCA()
        let renewThreshold = Date().addingTimeInterval(7 * 86_400)
        if let cached = leafCache[normalized], cached.expiresAt > renewThreshold {
            return cached
        }

        let now = Date()
        let notBefore = now.addingTimeInterval(-3600)
        let notAfter = now.addingTimeInterval(365 * 86_400) // Under Apple's 398-day TLS leaf limit.
        let leafSKI = Data(SHA256.hash(data: state.leafKey.publicKey.x963Representation).prefix(20))
        let leafDER = try Self.signCertificate(
            serial: Self.randomSerial(),
            issuer: state.subjectNameDER,
            subject: Self.distinguishedName(commonName: normalized),
            publicKey: state.leafKey.publicKey,
            notBefore: notBefore,
            notAfter: notAfter,
            extensions: [
                Self.extensionDER(Self.oidBasicConstraints, critical: true, RunRouteDER.seq([])),
                // digitalSignature (bit 0 = 0x80, 7 unused trailing bits)
                Self.extensionDER(Self.oidKeyUsage, critical: true, RunRouteDER.tlv(0x03, Data([0x07, 0x80]))),
                Self.extensionDER(Self.oidExtKeyUsage, RunRouteDER.seq([Self.oidServerAuth])),
                // dNSName [2] IMPLICIT IA5String
                Self.extensionDER(Self.oidSAN, RunRouteDER.seq([RunRouteDER.implicit(2, Data(normalized.utf8))])),
                Self.extensionDER(Self.oidSKI, RunRouteDER.octetString(leafSKI)),
                Self.extensionDER(Self.oidAKI, RunRouteDER.seq([RunRouteDER.implicit(0, state.ski)])),
            ],
            signer: state.key
        )

        guard let leafCert = SecCertificateCreateWithData(nil, leafDER as CFData) else {
            throw RunRouteTLSError.certificateCreationFailed
        }

        let passphrase = UUID().uuidString
        let pkcs12 = Self.buildPKCS12(key: state.leafKey, certDER: leafDER, password: passphrase)
        var imported: CFArray?
        let status = SecPKCS12Import(
            pkcs12 as CFData,
            [
                kSecImportExportPassphrase as String: passphrase,
                kSecImportToMemoryOnly as String: true,
            ] as CFDictionary,
            &imported
        )
        guard status == errSecSuccess,
              let items = imported as? [[String: Any]],
              let rawIdentity = items.first?[kSecImportItemIdentity as String]
        else {
            throw RunRouteTLSError.identityImportFailed(status)
        }
        let secIdentityRef = rawIdentity as! SecIdentity
        guard let tlsIdentity = sec_identity_create_with_certificates(
            secIdentityRef,
            [leafCert, state.certificate] as CFArray
        ) else {
            throw RunRouteTLSError.certificateCreationFailed
        }

        let result = LocalTLSIdentity(
            secIdentity: tlsIdentity,
            leafDER: leafDER,
            caDER: state.certDER,
            expiresAt: notAfter
        )
        if leafCache.count >= maxCachedLeaves {
            leafCache.removeAll(keepingCapacity: true)
        }
        leafCache[normalized] = result
        return result
    }

    private nonisolated struct TrustBox: @unchecked Sendable {
        let trust: SecTrust
    }

    /// Verifies a `SecTrust` presented to `WKWebView` strictly against Flowcy's
    /// local Root CA for the exact requested `*.localhost` hostname without
    /// blocking the main thread.
    nonisolated static func verifyServerTrust(_ trust: SecTrust, host: String, caDER: Data) async -> Bool {
        let normalized = host.lowercased()
        guard RunProxyRequest.isValidLocalhostHostname(normalized) else { return false }
        let box = TrustBox(trust: trust)
        return await Task.detached(priority: .userInitiated) {
            guard let caCertificate = SecCertificateCreateWithData(nil, caDER as CFData) else { return false }
            let policy = SecPolicyCreateSSL(true, normalized as CFString)
            guard SecTrustSetPolicies(box.trust, policy) == errSecSuccess,
                  SecTrustSetAnchorCertificates(box.trust, [caCertificate] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(box.trust, true) == errSecSuccess
            else { return false }
            var error: CFError?
            return SecTrustEvaluateWithError(box.trust, &error)
        }.value
    }

    /// Silently checks whether macOS (Safari, Chrome, curl) currently trusts
    /// Flowcy's local Root CA for SSL without prompting the user.
    func isTrustedInKeychain() -> Bool {
        guard let probe = try? identity(for: "trust-check.localhost"),
              let leaf = SecCertificateCreateWithData(nil, probe.leafDER as CFData),
              let caCert = SecCertificateCreateWithData(nil, probe.caDER as CFData)
        else { return false }

        let policy = SecPolicyCreateSSL(true, "trust-check.localhost" as CFString)
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates([leaf, caCert] as CFArray, policy, &trust) == errSecSuccess,
              let trust
        else { return false }

        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    /// Adds Flowcy's local Root CA to the user's login keychain as a trusted SSL root.
    /// macOS presents its native Touch ID / password authorization sheet.
    func trustInKeychain() async throws {
        let certURL = try ensureCACertificateFile()
        try await Self.runSecurity(["add-trusted-cert", "-r", "trustRoot", "-p", "ssl", certURL.path])
    }

    /// Removes Flowcy's local Root CA trust and certificate from the user's keychain.
    func removeTrustFromKeychain() async throws {
        let certURL = try ensureCACertificateFile()
        let der = try ensureCA().certDER
        let sha1 = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
        _ = try? await Self.runSecurity(["remove-trusted-cert", certURL.path])
        try await Self.runSecurity(["delete-certificate", "-Z", sha1])
    }

    // MARK: - CA Persistence

    private func ensureCA() throws -> CAState {
        let renewThreshold = Date().addingTimeInterval(30 * 86_400)
        if let ca, ca.notAfter > renewThreshold {
            return ca
        }

        let caKeyURL = directory.appendingPathComponent("ca.key.pem")
        let leafKeyURL = directory.appendingPathComponent("leaf.key.pem")
        let certURL = caCertificateURL

        if let loaded = loadExistingCA(caKeyURL: caKeyURL, leafKeyURL: leafKeyURL, certURL: certURL, minNotAfter: renewThreshold) {
            self.ca = loaded
            return loaded
        }

        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let caKey = P256.Signing.PrivateKey()
        let leafKey = loadOrCreateLeafKey(at: leafKeyURL)
        let now = Date()
        let notBefore = now.addingTimeInterval(-3600)
        let notAfter = now.addingTimeInterval(3650 * 86_400) // 10 years
        let subject = Self.distinguishedName(commonName: "Flowcy Local Development CA", organization: "Flowcy")
        let ski = Data(SHA256.hash(data: caKey.publicKey.x963Representation).prefix(20))

        let certDER = try Self.signCertificate(
            serial: Self.randomSerial(),
            issuer: subject,
            subject: subject,
            publicKey: caKey.publicKey,
            notBefore: notBefore,
            notAfter: notAfter,
            extensions: [
                Self.extensionDER(Self.oidBasicConstraints, critical: true, RunRouteDER.seq([RunRouteDER.bool(true), RunRouteDER.integer(0)])),
                // keyCertSign (bit 5) | cRLSign (bit 6) = 0x06, 1 unused trailing bit
                Self.extensionDER(Self.oidKeyUsage, critical: true, RunRouteDER.tlv(0x03, Data([0x01, 0x06]))),
                Self.extensionDER(Self.oidSKI, RunRouteDER.octetString(ski)),
            ],
            signer: caKey
        )

        guard let certificate = SecCertificateCreateWithData(nil, certDER as CFData) else {
            throw RunRouteTLSError.certificateCreationFailed
        }

        try writePrivateFile(Data(caKey.pemRepresentation.utf8), to: caKeyURL)
        try writePrivateFile(Data(leafKey.pemRepresentation.utf8), to: leafKeyURL)
        try Data(Self.pemEncode(certDER, label: "CERTIFICATE").utf8).write(to: certURL, options: .atomic)

        let state = CAState(
            key: caKey,
            leafKey: leafKey,
            certDER: certDER,
            certificate: certificate,
            subjectNameDER: subject,
            ski: ski,
            notAfter: notAfter
        )
        self.ca = state
        self.leafCache.removeAll()
        return state
    }

    private func loadOrCreateLeafKey(at url: URL) -> P256.Signing.PrivateKey {
        if let pem = try? String(contentsOf: url, encoding: .utf8),
           let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
            return key
        }
        return P256.Signing.PrivateKey()
    }

    private func loadExistingCA(
        caKeyURL: URL,
        leafKeyURL: URL,
        certURL: URL,
        minNotAfter: Date
    ) -> CAState? {
        guard let keyPEM = try? String(contentsOf: caKeyURL, encoding: .utf8),
              let caKey = try? P256.Signing.PrivateKey(pemRepresentation: keyPEM),
              let certPEM = try? String(contentsOf: certURL, encoding: .utf8),
              let certDER = Self.pemDecode(certPEM, label: "CERTIFICATE"),
              let certificate = SecCertificateCreateWithData(nil, certDER as CFData),
              let notAfter = Self.extractNotAfter(from: certDER),
              notAfter > minNotAfter
        else { return nil }

        let leafKey: P256.Signing.PrivateKey
        if let leafPEM = try? String(contentsOf: leafKeyURL, encoding: .utf8),
           let loadedLeaf = try? P256.Signing.PrivateKey(pemRepresentation: leafPEM) {
            leafKey = loadedLeaf
        } else {
            leafKey = P256.Signing.PrivateKey()
            try? writePrivateFile(Data(leafKey.pemRepresentation.utf8), to: leafKeyURL)
        }

        let subject = Self.distinguishedName(commonName: "Flowcy Local Development CA", organization: "Flowcy")
        let ski = Data(SHA256.hash(data: caKey.publicKey.x963Representation).prefix(20))
        return CAState(
            key: caKey,
            leafKey: leafKey,
            certDER: certDER,
            certificate: certificate,
            subjectNameDER: subject,
            ski: ski,
            notAfter: notAfter
        )
    }

    private func writePrivateFile(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: temp.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    }

    private nonisolated static func runSecurity(_ arguments: [String]) async throws {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            process.arguments = arguments
            let stderr = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = stderr
            try process.run()
            let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let text = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw RunRouteTLSError.keychainCommandFailed(text)
            }
        }.value
    }
}
