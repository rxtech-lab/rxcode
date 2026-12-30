import Foundation
import Network
import RuntimeProtocol

/// Per paired connection. A file offer must never affect chat, management, or
/// another revision. After a failed attempt, keep reading that revision over the
/// relay until the user reloads its metadata.
nonisolated struct RuntimeDownloadRoutes {
    private struct Offer {
        let revision: String
        var direct: URL?
    }
    private var offers: [Offer] = []

    mutating func received(_ metadata: RuntimeFileMetadata, on machine: ExecutionMachine) {
        guard metadata.size > RuntimeFileMetadata.attachmentLimit, !metadata.revision.isEmpty,
              machine.relay != nil else { return }
        let direct = machine.direct ?? metadata.downloadURL.flatMap(Self.advertisedURL)
        offers.removeAll { $0.revision == metadata.revision }
        if offers.count >= 32 { offers.removeFirst() }
        offers.append(Offer(revision: metadata.revision, direct: direct))
    }

    func endpoint(for command: RuntimeCommand, default direct: URL?) -> URL? {
        guard case .readRange(_, _, let revision, _, _) = command,
              let offer = offers.first(where: { $0.revision == revision }) else { return direct }
        return offer.direct
    }

    mutating func failed(_ command: RuntimeCommand, at url: URL) {
        guard case .readRange(_, _, let revision, _, _) = command,
              let index = offers.firstIndex(where: { $0.revision == revision && $0.direct == url }) else { return }
        offers[index].direct = nil
    }

    /// Pairing can explicitly trust a private hostname. An automatic offer can
    /// only target the runtime path on a public IP literal, without DNS or credentials.
    static func advertisedURL(_ value: String) -> URL? {
        guard let url = URL(string: value, encodingInvalidCharacters: false),
              let scheme = url.scheme, scheme == "http" || scheme == "https",
              let port = url.port, (1...65535).contains(port),
              let host = url.host(), !host.contains("%") else { return nil }
        let authority = host.contains(":") ? "[\(host)]" : host
        guard value == "\(scheme)://\(authority):\(port)/runtime" else { return nil }
        if let address = IPv4Address(host) {
            let ip = address.rawValue
            switch (ip[0], ip[1], ip[2]) {
            case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _), (172, 16...31, _),
                 (192, 0, 0), (192, 0, 2), (192, 168, _), (198, 18...19, _), (198, 51, 100),
                 (203, 0, 113), (224..., _, _): return nil
            default: return url
            }
        }
        guard let address = IPv6Address(host),
              address.rawValue[0] & 0xe0 == 0x20,
              !address.rawValue.starts(with: [0x20, 0x01, 0x0d, 0xb8]) else { return nil }
        return url
    }
}

/// Never forward an encrypted range request to a redirect or send browser cookies.
nonisolated private final class DownloadDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

extension RuntimeDownloadRoutes {
    nonisolated static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: DownloadDelegate(), delegateQueue: nil)
    }()
}
