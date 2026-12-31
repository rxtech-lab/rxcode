import CommonCrypto
import CryptoKit
import Foundation
import Security

extension RunRouteTLSAuthority {
    // MARK: - X.509 & PKCS#12 Encoding

    nonisolated static let oidECPublicKey = RunRouteDER.oid([1, 2, 840, 10045, 2, 1])
    nonisolated static let oidPrime256v1 = RunRouteDER.oid([1, 2, 840, 10045, 3, 1, 7])
    nonisolated static let oidECDSASHA256 = RunRouteDER.oid([1, 2, 840, 10045, 4, 3, 2])
    nonisolated static let oidCN = RunRouteDER.oid([2, 5, 4, 3])
    nonisolated static let oidOrg = RunRouteDER.oid([2, 5, 4, 10])
    nonisolated static let oidBasicConstraints = RunRouteDER.oid([2, 5, 29, 19])
    nonisolated static let oidKeyUsage = RunRouteDER.oid([2, 5, 29, 15])
    nonisolated static let oidExtKeyUsage = RunRouteDER.oid([2, 5, 29, 37])
    nonisolated static let oidServerAuth = RunRouteDER.oid([1, 3, 6, 1, 5, 5, 7, 3, 1])
    nonisolated static let oidSAN = RunRouteDER.oid([2, 5, 29, 17])
    nonisolated static let oidSKI = RunRouteDER.oid([2, 5, 29, 14])
    nonisolated static let oidAKI = RunRouteDER.oid([2, 5, 29, 35])
    private nonisolated static let oidData = RunRouteDER.oid([1, 2, 840, 113549, 1, 7, 1])
    private nonisolated static let oidShroudedKeyBag = RunRouteDER.oid([1, 2, 840, 113549, 1, 12, 10, 1, 2])
    private nonisolated static let oidCertBag = RunRouteDER.oid([1, 2, 840, 113549, 1, 12, 10, 1, 3])
    private nonisolated static let oidX509Cert = RunRouteDER.oid([1, 2, 840, 113549, 1, 9, 22, 1])
    private nonisolated static let oidLocalKeyID = RunRouteDER.oid([1, 2, 840, 113549, 1, 9, 21])
    private nonisolated static let oidPBES2 = RunRouteDER.oid([1, 2, 840, 113549, 1, 5, 13])
    private nonisolated static let oidPBKDF2 = RunRouteDER.oid([1, 2, 840, 113549, 1, 5, 12])
    private nonisolated static let oidHMACSHA256 = RunRouteDER.oid([1, 2, 840, 113549, 2, 9])
    private nonisolated static let oidAES256CBC = RunRouteDER.oid([2, 16, 840, 1, 101, 3, 4, 1, 42])
    private nonisolated static let oidSHA256 = RunRouteDER.oid([2, 16, 840, 1, 101, 3, 4, 2, 1])

    nonisolated static func distinguishedName(commonName: String, organization: String? = nil) -> Data {
        var rdns: [Data] = []
        if let organization {
            rdns.append(RunRouteDER.set([RunRouteDER.seq([oidOrg, RunRouteDER.utf8String(organization)])]))
        }
        rdns.append(RunRouteDER.set([RunRouteDER.seq([oidCN, RunRouteDER.utf8String(commonName)])]))
        return RunRouteDER.seq(rdns)
    }

    private nonisolated static func spki(for key: P256.Signing.PublicKey) -> Data {
        RunRouteDER.seq([
            RunRouteDER.seq([oidECPublicKey, oidPrime256v1]),
            RunRouteDER.bitString(key.x963Representation),
        ])
    }

    nonisolated static func spkiHash(for key: P256.Signing.PublicKey) -> String {
        Data(SHA256.hash(data: spki(for: key))).base64EncodedString()
    }

    nonisolated static func extensionDER(_ oid: Data, critical: Bool = false, _ value: Data) -> Data {
        var parts = [oid]
        if critical { parts.append(RunRouteDER.bool(true)) }
        parts.append(RunRouteDER.octetString(value))
        return RunRouteDER.seq(parts)
    }

    nonisolated static func randomSerial() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] &= 0x7F
        if bytes.allSatisfy({ $0 == 0 }) { bytes[15] = 1 }
        return Data(bytes)
    }

    nonisolated static func signCertificate(
        serial: Data,
        issuer: Data,
        subject: Data,
        publicKey: P256.Signing.PublicKey,
        notBefore: Date,
        notAfter: Date,
        extensions: [Data],
        signer: P256.Signing.PrivateKey
    ) throws -> Data {
        let sigAlg = RunRouteDER.seq([oidECDSASHA256])
        let tbs = RunRouteDER.seq([
            RunRouteDER.explicit(0, RunRouteDER.integer(2)), // X.509 v3
            RunRouteDER.integer(serial),
            sigAlg,
            issuer,
            RunRouteDER.seq([RunRouteDER.time(notBefore), RunRouteDER.time(notAfter)]),
            subject,
            spki(for: publicKey),
            RunRouteDER.explicit(3, RunRouteDER.seq(extensions)),
        ])
        let signature = try signer.signature(for: tbs).derRepresentation
        return RunRouteDER.seq([tbs, sigAlg, RunRouteDER.bitString(signature)])
    }

    private nonisolated static func pkcs8PrivateKey(_ key: P256.Signing.PrivateKey) -> Data {
        let ecKey = RunRouteDER.seq([
            RunRouteDER.integer(1),
            RunRouteDER.octetString(key.rawRepresentation),
            RunRouteDER.explicit(0, oidPrime256v1),
            RunRouteDER.explicit(1, RunRouteDER.bitString(key.publicKey.x963Representation)),
        ])
        return RunRouteDER.seq([
            RunRouteDER.integer(0),
            RunRouteDER.seq([oidECPublicKey, oidPrime256v1]),
            RunRouteDER.octetString(ecKey),
        ])
    }

    private nonisolated static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    private nonisolated static func pbkdf2SHA256(password: String, salt: Data, iterations: UInt32, keyLength: Int) -> Data {
        var derived = Data(count: keyLength)
        let passBytes = Array(password.utf8)
        _ = derived.withUnsafeMutableBytes { outBuf in
            salt.withUnsafeBytes { saltBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passBytes, passBytes.count,
                    saltBuf.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    outBuf.bindMemory(to: UInt8.self).baseAddress, keyLength
                )
            }
        }
        return derived
    }

    private nonisolated static func aes256CBCEncrypt(plaintext: Data, key: Data, iv: Data) -> Data {
        let capacity = plaintext.count + kCCBlockSizeAES128
        var out = Data(count: capacity)
        var moved = 0
        _ = out.withUnsafeMutableBytes { outBuf in
            plaintext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, key.count, ivBuf.baseAddress,
                            inBuf.baseAddress, plaintext.count,
                            outBuf.baseAddress, capacity, &moved
                        )
                    }
                }
            }
        }
        return out.prefix(moved)
    }

    /// RFC 7292 Appendix B.2 KDF using SHA-256 (u=32, v=64) for PKCS#12 MAC.
    private nonisolated static func pkcs12KDFSHA256(password: String, salt: Data, iterations: Int, id: UInt8, length: Int) -> Data {
        let u = 32, v = 64
        let d = [UInt8](repeating: id, count: v)
        var passBytes: [UInt8] = []
        for unit in password.utf16 {
            passBytes.append(UInt8(unit >> 8))
            passBytes.append(UInt8(unit & 0xFF))
        }
        passBytes.append(contentsOf: [0, 0])
        func pad(_ input: [UInt8]) -> [UInt8] {
            guard !input.isEmpty else { return [] }
            let count = v * ((input.count + v - 1) / v)
            return (0..<count).map { input[$0 % input.count] }
        }
        var iBuf = pad([UInt8](salt)) + pad(passBytes)
        var result = Data()
        while result.count < length {
            var a = Data(SHA256.hash(data: Data(d + iBuf)))
            for _ in 1..<iterations { a = Data(SHA256.hash(data: a)) }
            result.append(a)
            if result.count >= length { break }
            let b = (0..<v).map { a[$0 % u] }
            for j in stride(from: 0, to: iBuf.count, by: v) {
                var carry: UInt16 = 1
                for k in stride(from: v - 1, through: 0, by: -1) {
                    let sum = UInt16(iBuf[j + k]) + UInt16(b[k]) + carry
                    iBuf[j + k] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
            }
        }
        return result.prefix(length)
    }

    nonisolated static func buildPKCS12(key: P256.Signing.PrivateKey, certDER: Data, password: String) -> Data {
        let keyID = Data(SHA256.hash(data: key.publicKey.x963Representation).prefix(20))
        let localKeyIDAttr = RunRouteDER.set([RunRouteDER.seq([oidLocalKeyID, RunRouteDER.set([RunRouteDER.octetString(keyID)])])])

        let encSalt = randomBytes(16)
        let iv = randomBytes(16)
        let iterations: UInt32 = 1000
        let encKey = pbkdf2SHA256(password: password, salt: encSalt, iterations: iterations, keyLength: 32)
        let ciphertext = aes256CBCEncrypt(plaintext: pkcs8PrivateKey(key), key: encKey, iv: iv)
        let pbes2Alg = RunRouteDER.seq([
            oidPBES2,
            RunRouteDER.seq([
                RunRouteDER.seq([
                    oidPBKDF2,
                    RunRouteDER.seq([
                        RunRouteDER.octetString(encSalt),
                        RunRouteDER.integer(UInt64(iterations)),
                        RunRouteDER.seq([oidHMACSHA256, RunRouteDER.null()]),
                    ]),
                ]),
                RunRouteDER.seq([oidAES256CBC, RunRouteDER.octetString(iv)]),
            ]),
        ])
        let encryptedKeyInfo = RunRouteDER.seq([pbes2Alg, RunRouteDER.octetString(ciphertext)])
        let keyBag = RunRouteDER.seq([oidShroudedKeyBag, RunRouteDER.explicit(0, encryptedKeyInfo), localKeyIDAttr])
        let certBag = RunRouteDER.seq([
            oidCertBag,
            RunRouteDER.explicit(0, RunRouteDER.seq([oidX509Cert, RunRouteDER.explicit(0, RunRouteDER.octetString(certDER))])),
            localKeyIDAttr,
        ])
        let safeContents = RunRouteDER.seq([keyBag, certBag])
        let authSafeContent = RunRouteDER.seq([RunRouteDER.seq([oidData, RunRouteDER.explicit(0, RunRouteDER.octetString(safeContents))])])

        let macSalt = randomBytes(16)
        let macKey = SymmetricKey(data: pkcs12KDFSHA256(password: password, salt: macSalt, iterations: 1, id: 3, length: 32))
        let mac = Data(HMAC<SHA256>.authenticationCode(for: authSafeContent, using: macKey))
        let macData = RunRouteDER.seq([
            RunRouteDER.seq([RunRouteDER.seq([oidSHA256, RunRouteDER.null()]), RunRouteDER.octetString(mac)]),
            RunRouteDER.octetString(macSalt),
            RunRouteDER.integer(1),
        ])
        return RunRouteDER.seq([
            RunRouteDER.integer(3),
            RunRouteDER.seq([oidData, RunRouteDER.explicit(0, RunRouteDER.octetString(authSafeContent))]),
            macData,
        ])
    }

    nonisolated static func pemEncode(_ der: Data, label: String) -> String {
        "-----BEGIN \(label)-----\n"
            + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END \(label)-----\n"
    }

    nonisolated static func pemDecode(_ pem: String, label: String) -> Data? {
        let begin = "-----BEGIN \(label)-----"
        let end = "-----END \(label)-----"
        guard let startRange = pem.range(of: begin),
              let endRange = pem.range(of: end, range: startRange.upperBound..<pem.endIndex)
        else { return nil }
        let body = pem[startRange.upperBound..<endRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        return Data(base64Encoded: body)
    }

    /// Reads the `notAfter` field from a DER-encoded X.509 certificate's TBSCertificate.
    nonisolated static func extractNotAfter(from certDER: Data) -> Date? {
        var outer = DERReader(certDER)
        guard var cert = outer.readElement(expectedTag: 0x30),
              var tbs = cert.readElement(expectedTag: 0x30)
        else { return nil }
        if tbs.peekTag() == 0xA0 { _ = tbs.readElement(expectedTag: 0xA0) }
        guard tbs.readElement(expectedTag: 0x02) != nil,
              tbs.readElement(expectedTag: 0x30) != nil,
              tbs.readElement(expectedTag: 0x30) != nil,
              var validity = tbs.readElement(expectedTag: 0x30),
              validity.readTime() != nil
        else { return nil }
        return validity.readTime()
    }
}

// MARK: - Minimal ASN.1 DER Builder & Reader

nonisolated enum RunRouteDER {
    static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var n = count
        while n > 0 { bytes.insert(UInt8(n & 0xFF), at: 0); n >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + length(content.count) + content
    }

    static func seq(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func octetString(_ data: Data) -> Data { tlv(0x04, data) }
    static func bitString(_ data: Data) -> Data { tlv(0x03, Data([0x00]) + data) }
    static func utf8String(_ string: String) -> Data { tlv(0x0C, Data(string.utf8)) }
    static func null() -> Data { Data([0x05, 0x00]) }
    static func bool(_ value: Bool) -> Data { Data([0x01, 0x01, value ? 0xFF : 0x00]) }

    static func integer(_ raw: Data) -> Data {
        var bytes = [UInt8](raw)
        while bytes.count > 1 && bytes[0] == 0 { bytes.removeFirst() }
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, Data(bytes))
    }

    static func integer(_ value: UInt64) -> Data {
        var v = value
        var bytes: [UInt8] = []
        repeat { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 } while v > 0
        return integer(Data(bytes))
    }

    static func oid(_ arcs: [UInt64]) -> Data {
        var out = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            var v = arc
            var chunk: [UInt8] = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 {
                chunk.insert(UInt8((v & 0x7F) | 0x80), at: 0)
                v >>= 7
            }
            out.append(contentsOf: chunk)
        }
        return tlv(0x06, Data(out))
    }

    static func explicit(_ tag: UInt8, _ content: Data) -> Data { tlv(0xA0 | tag, content) }
    static func implicit(_ tag: UInt8, _ content: Data) -> Data { tlv(0x80 | tag, content) }

    /// RFC 5280 §4.1.2.5: UTCTime through 2049, GeneralizedTime from 2050 onward.
    static func time(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let year = calendar.component(.year, from: date)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if year < 2050 {
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Data(formatter.string(from: date).utf8))
        } else {
            formatter.dateFormat = "yyyyMMddHHmmss'Z'"
            return tlv(0x18, Data(formatter.string(from: date).utf8))
        }
    }
}

private nonisolated struct DERReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    func peekTag() -> UInt8? {
        offset < data.endIndex ? data[offset] : nil
    }

    mutating func readElement(expectedTag: UInt8) -> DERReader? {
        guard offset < data.endIndex, data[offset] == expectedTag else { return nil }
        offset += 1
        guard offset < data.endIndex else { return nil }
        let firstLen = data[offset]
        offset += 1
        let length: Int
        if firstLen < 0x80 {
            length = Int(firstLen)
        } else {
            let count = Int(firstLen & 0x7F)
            guard count > 0, count <= 4, offset + count <= data.endIndex else { return nil }
            var value = 0
            for _ in 0..<count {
                value = (value << 8) | Int(data[offset])
                offset += 1
            }
            length = value
        }
        guard offset + length <= data.endIndex else { return nil }
        let slice = data[offset..<(offset + length)]
        offset += length
        return DERReader(Data(slice))
    }

    mutating func readTime() -> Date? {
        guard let tag = peekTag(), tag == 0x17 || tag == 0x18,
              let content = readElement(expectedTag: tag)
        else { return nil }
        let text = String(decoding: content.data, as: UTF8.self)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = tag == 0x17 ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        return formatter.date(from: text)
    }
}

// MARK: - TLS ClientHello SNI Parser

/// Extracts the RFC 6066 Server Name Indication (SNI) hostname from an
/// unencrypted TLS ClientHello record so the proxy can select the matching
/// per-hostname certificate before completing the TLS handshake.
nonisolated enum TLSClientHelloParser {
    enum ParseResult: Equatable, Sendable {
        case incomplete
        case invalid
        case serverName(String?)
    }

    static let maxRecordLength = 16_384

    static func parse(_ bytes: [UInt8]) -> ParseResult {
        guard bytes.count >= 5 else { return .incomplete }
        guard bytes[0] == 0x16, bytes[1] == 0x03 else { return .invalid }
        let recordLength = (Int(bytes[3]) << 8) | Int(bytes[4])
        guard recordLength >= 4, recordLength <= maxRecordLength else { return .invalid }
        let totalLength = 5 + recordLength
        guard bytes.count >= totalLength else { return .incomplete }

        var i = 5
        let recordEnd = totalLength

        guard bytes[i] == 0x01 else { return .invalid }
        let hsLength = (Int(bytes[i + 1]) << 16) | (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
        i += 4
        guard hsLength > 0, i + hsLength <= recordEnd else { return .invalid }
        let end = i + hsLength

        guard i + 34 <= end else { return .invalid }
        i += 34

        guard i + 1 <= end else { return .invalid }
        let sessionLen = Int(bytes[i]); i += 1
        guard i + sessionLen <= end else { return .invalid }
        i += sessionLen

        guard i + 2 <= end else { return .invalid }
        let suitesLen = (Int(bytes[i]) << 8) | Int(bytes[i + 1]); i += 2
        guard suitesLen >= 2, suitesLen % 2 == 0, i + suitesLen <= end else { return .invalid }
        i += suitesLen

        guard i + 1 <= end else { return .invalid }
        let compLen = Int(bytes[i]); i += 1
        guard compLen >= 1, i + compLen <= end else { return .invalid }
        i += compLen

        guard i < end else { return .serverName(nil) }
        guard i + 2 <= end else { return .invalid }
        let extTotalLen = (Int(bytes[i]) << 8) | Int(bytes[i + 1]); i += 2
        guard i + extTotalLen <= end else { return .invalid }
        let extEnd = i + extTotalLen

        while i + 4 <= extEnd {
            let extType = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
            let extLen = (Int(bytes[i + 2]) << 8) | Int(bytes[i + 3])
            i += 4
            guard i + extLen <= extEnd else { return .invalid }
            if extType == 0x0000 {
                guard extLen >= 2 else { return .invalid }
                let listLen = (Int(bytes[i]) << 8) | Int(bytes[i + 1])
                var s = i + 2
                let listEnd = s + listLen
                guard listEnd <= i + extLen else { return .invalid }
                while s + 3 <= listEnd {
                    let nameType = bytes[s]
                    let nameLen = (Int(bytes[s + 1]) << 8) | Int(bytes[s + 2])
                    s += 3
                    guard s + nameLen <= listEnd else { return .invalid }
                    if nameType == 0x00 {
                        let slice = bytes[s..<(s + nameLen)]
                        guard slice.allSatisfy({ $0 < 128 }) else { return .invalid }
                        return .serverName(String(decoding: slice, as: UTF8.self).lowercased())
                    }
                    s += nameLen
                }
                return .serverName(nil)
            }
            i += extLen
        }
        return .serverName(nil)
    }
}
