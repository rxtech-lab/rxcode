import CryptoKit
import Foundation
import NIOHTTP1

nonisolated enum RunProxyScheme: String, Sendable {
    case http
    case https
}

nonisolated struct RunProxyRequest {
    let original: HTTPRequestHead
    let host: String
    let authority: String
    let port: Int
    let scheme: RunProxyScheme
    let expectedAccept: String?

    static func isValidLocalhostHostname(_ hostname: String) -> Bool {
        let lower = hostname.lowercased()
        guard lower.utf8.allSatisfy({ $0 < 128 }), lower.hasSuffix(".localhost") else { return false }
        let label = lower.dropLast(".localhost".count)
        return (1...63).contains(label.count) && label.first != "-" && label.last != "-"
            && label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
    }

    init?(_ head: HTTPRequestHead, port: Int, scheme: RunProxyScheme = .http, tlsServerName: String? = nil) {
        let headers = head.headers
        guard head.version == .http1_1, head.method != .CONNECT,
              head.uri.hasPrefix("/"), !head.uri.hasPrefix("//"),
              headers["host"].count == 1, let authority = headers.first(name: "host"),
              authority.utf8.allSatisfy({ $0 < 128 }),
              authority.lowercased().hasSuffix(".localhost:\(port)"),
              headers.validFraming
        else { return nil }

        let hostname = String(authority.lowercased().dropLast(":\(port)".count))
        guard Self.isValidLocalhostHostname(hostname) else { return nil }
        if let tlsServerName, hostname != tlsServerName.lowercased() {
            return nil
        }

        if headers.contains(name: "upgrade") || headers.connectionTokens.contains("upgrade") {
            guard head.method == .GET, headers.webSocketUpgrade,
                  !headers.contains(name: "transfer-encoding"),
                  (headers.first(name: "content-length") ?? "0") == "0",
                  headers["sec-websocket-version"] == ["13"],
                  headers["sec-websocket-key"].count == 1,
                  let key = headers.first(name: "sec-websocket-key"),
                  Data(base64Encoded: key)?.count == 16
            else { return nil }
            // RFC 6455 section 4.2.2. Only the matching 101 can switch to raw forwarding.
            let challenge = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            expectedAccept = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
        } else {
            expectedAccept = nil
        }

        original = head
        self.port = port
        self.authority = authority
        self.host = hostname
        self.scheme = scheme
    }

    func forwarded(to destination: RunDestination, clientIP: String) -> HTTPRequestHead {
        var head = original
        head.headers = original.headers.endToEnd
        if destination.rewriteHost {
            head.headers.replaceOrAdd(name: "Host", value: "localhost:\(destination.port)")
        }
        for (name, _) in head.headers {
            let field = name.lowercased()
            if field == "forwarded" || field.hasPrefix("x-forwarded-") || field == "x-real-ip" {
                head.headers.remove(name: name)
            }
        }
        let node = clientIP.contains(":") ? "\"[\(clientIP)]\"" : clientIP
        head.headers.add(name: "Forwarded", value: "for=\(node);host=\"\(authority)\";proto=\(scheme.rawValue)")
        head.headers.add(name: "X-Forwarded-For", value: clientIP)
        head.headers.add(name: "X-Forwarded-Host", value: authority)
        head.headers.add(name: "X-Forwarded-Port", value: String(port))
        head.headers.add(name: "X-Forwarded-Proto", value: scheme.rawValue)
        if expectedAccept != nil {
            head.headers.addWebSocketUpgrade()
        } else {
            head.headers.add(name: "Connection", value: "close")
        }
        return head
    }

    func response(_ source: HTTPResponseHead) -> HTTPResponseHead? {
        guard source.headers.validFraming else { return nil }
        var head = HTTPResponseHead(version: .http1_1, status: source.status, headers: source.headers.endToEnd)
        if source.status == .switchingProtocols {
            guard let expectedAccept, source.headers.webSocketUpgrade,
                  source.headers["sec-websocket-accept"] == [expectedAccept]
            else { return nil }
            head.headers.addWebSocketUpgrade()
        } else if !original.isKeepAlive || expectedAccept != nil {
            head.headers.add(name: "Connection", value: "close")
        }
        if original.method == .HEAD || !source.status.mayHaveResponseBody {
            head.headers.remove(name: "transfer-encoding")
        } else if !head.headers.contains(name: "content-length") {
            head.headers.replaceOrAdd(name: "Transfer-Encoding", value: "chunked")
        }
        return head
    }
}

private nonisolated extension HTTPHeaders {
    var connectionTokens: [String] {
        self[canonicalForm: "connection"].map { $0.lowercased() }
    }

    var validFraming: Bool {
        let encodings = self["transfer-encoding"].map { $0.lowercased() }
        guard encodings.isEmpty || (encodings == ["chunked"] && !contains(name: "content-length")) else {
            return false
        }
        return !connectionTokens.contains { ["host", "content-length", "transfer-encoding"].contains($0) }
    }

    var webSocketUpgrade: Bool {
        connectionTokens.contains("upgrade") && self["upgrade"].map { $0.lowercased() } == ["websocket"]
    }

    mutating func addWebSocketUpgrade() {
        add(name: "Connection", value: "Upgrade")
        add(name: "Upgrade", value: "websocket")
    }

    var endToEnd: HTTPHeaders {
        var result = self
        let removed = [
            "connection", "keep-alive", "proxy-connection", "proxy-authenticate",
            "proxy-authorization", "upgrade", "te", "trailer"
        ]
        for name in removed + connectionTokens { result.remove(name: name) }
        if contains(name: "transfer-encoding") {
            result.replaceOrAdd(name: "Transfer-Encoding", value: "chunked")
        }
        return result
    }
}
