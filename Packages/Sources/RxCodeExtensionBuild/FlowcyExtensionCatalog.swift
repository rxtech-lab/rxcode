#if os(macOS)
import Foundation
import RxCodeCore
import RxCodeExtensionDistribution

public struct CatalogExtensionRelease: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let pluginApi: String
    public let size: Int
    public let sha256: String
    public let signatureFormat: String
    public let signature: String
    public let keyId: String
    public let cdhashes: String
    public let manifest: ExtensionManifest?
    private let iconUrl: String?
    private let imageUrl: String?
    public var iconURL: URL? { Self.artworkURL(iconUrl) }
    public var imageURL: URL? { Self.artworkURL(imageUrl) }

    private static func artworkURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    public struct Verification: Decodable, Equatable, Sendable { public let publisher: String }
    public let signatureVerification: Verification?
    public var compatible: Bool {
        guard ExtensionManifest.supportedVersions.contains(pluginApi) else { return false }
        guard let manifest else { return pluginApi == "2.0" && id != ExtensionManifest.flowcyCutID }
        return manifest.pluginAPI == pluginApi && manifest.id == id && manifest.version == version && manifest.isCompatible && (try? manifest.validate()) != nil
    }

    public var envelope: ExtensionReleaseEnvelope {
        ExtensionReleaseEnvelope(keyId: keyId, id: id, version: version, pluginApi: pluginApi,
                                 sha256: sha256, cdhashes: cdhashes, signature: signature, format: signatureFormat)
    }
}

public protocol ExtensionCatalog: Sendable {
    func releases() async throws -> [CatalogExtensionRelease]
    func download(_ release: CatalogExtensionRelease, to file: URL) async throws
    func revocations() async throws -> (Data, HTTPURLResponse)
}

public struct FlowcyExtensionCatalog: ExtensionCatalog {
    private let base: URL
    private let session: URLSession
    private let accessToken: (@Sendable (Bool) async -> String?)?

    public init(accessToken: @escaping @Sendable (Bool) async -> String?) {
        self.accessToken = accessToken
        base = URL(string: "https://www.flowcy.dev/api/v1/extensions")!
        session = Self.session()
    }

    #if DEBUG
    public init(testBaseURL: URL) {
        base = testBaseURL
        accessToken = nil
        session = Self.session()
    }
    #endif

    private static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config, delegate: CatalogRedirects(), delegateQueue: nil)
    }

    public func releases() async throws -> [CatalogExtensionRelease] {
        struct Catalog: Decodable { let extensions: [CatalogExtensionRelease] }
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let url = base.appending(queryItems: [
            URLQueryItem(name: "pluginApi", value: ExtensionManifest.apiVersion),
            URLQueryItem(name: "marketplace", value: "1"),
            URLQueryItem(name: "arch", value: architecture)
        ])
        let (data, response) = try await read(url, maximum: 2 * 1024 * 1024, includeAccount: true)
        guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Catalog.self, from: data).extensions
    }

    public func revocations() async throws -> (Data, HTTPURLResponse) {
        try await read(base.appending(path: "revocations"), maximum: 1024 * 1024)
    }

    public func download(_ release: CatalogExtensionRelease, to file: URL) async throws {
        guard release.compatible else { throw ExtensionVerificationError.invalidPayload }
        try ExtensionCatalogService.validateID(release.id)
        guard release.version.range(of: #"\A[0-9]+(?:\.[0-9]+)*(?:[-+][0-9A-Za-z.-]+)*\z"#, options: .regularExpression) != nil,
              (1...ExtensionReleaseVerifier.maximumArchiveBytes).contains(release.size) else {
            throw ExtensionVerificationError.invalidPayload
        }
        let url = base.appending(component: release.id).appending(path: "releases")
            .appending(component: release.version).appending(path: "download").appending(queryItems: [URLQueryItem(name: "marketplace", value: "1")])
        let (data, response) = try await read(url, maximum: release.size, includeAccount: true)
        try Self.validateDownload(release, status: response.statusCode, byteCount: data.count)
        try data.write(to: file, options: .withoutOverwriting)
    }

    static func validateDownload(_ release: CatalogExtensionRelease, status: Int, byteCount: Int) throws {
        guard status == 200 else {
            throw CatalogAccessError.downloadFailed(release.name, release.version, status)
        }
        guard byteCount == release.size else {
            throw CatalogAccessError.incompleteDownload(release.name, release.version)
        }
    }

    private func read(_ url: URL, maximum: Int, includeAccount: Bool = false,
                      refreshingToken: Bool = false) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        if includeAccount, let accessToken {
            if let token = await accessToken(refreshingToken) {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        }
        let (bytes, raw) = try await session.bytes(for: request)
        guard let response = raw as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // Catalog responses and private bucket redirects only carry unsigned transport metadata.
        guard response.url?.scheme == base.scheme else { throw URLError(.secureConnectionFailed) }
        if includeAccount, accessToken != nil, response.url?.host == base.host {
            if response.statusCode == 401 {
                guard !refreshingToken else { throw CatalogAccessError.signInRequired }
                return try await read(url, maximum: maximum, includeAccount: true, refreshingToken: true)
            }
            if response.statusCode == 403 { throw CatalogAccessError.adminRequired }
        }
        guard response.expectedContentLength <= maximum else { throw URLError(.dataLengthExceedsMaximum) }
        var result = Data()
        for try await byte in bytes {
            guard result.count < maximum else { throw URLError(.dataLengthExceedsMaximum) }
            result.append(byte)
        }
        return (result, response)
    }
}

private enum CatalogAccessError: LocalizedError {
    case signInRequired
    case adminRequired
    case downloadFailed(String, String, Int)
    case incompleteDownload(String, String)

    var errorDescription: String? {
        switch self {
        case .signInRequired: return String(localized: "Sign in to Flowcy to access this release.")
        case .adminRequired: return String(localized: "Your Flowcy account cannot access this release.")
        case let .downloadFailed(name, version, status):
            if status == 404 || status == 410 {
                return String(localized: "The download for \(name) \(version) is unavailable (HTTP \(status)). Refresh the marketplace or try again later.")
            }
            return String(localized: "Couldn’t download \(name) \(version) (HTTP \(status)). Try again later.")
        case let .incompleteDownload(name, version):
            return String(localized: "The download for \(name) \(version) was incomplete. Try downloading it again.")
        }
    }
}

private final class CatalogRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let scheme = response.url?.scheme, request.url?.scheme == scheme else {
            completionHandler(nil)
            return
        }
        var downloadRequest = request
        downloadRequest.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(downloadRequest)
    }
}
#endif
