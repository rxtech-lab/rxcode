import Foundation
import RuntimeProtocol
import RxCodeCore
import RxCodeSync
import os

/// Talks to the autopilot service (deployed at `https://www.flowcy.dev`)
/// using the rxauth bearer obtained from `RxAuthService`. autopilot holds the
/// GitHub App installation tokens, so the macOS app never sees a GitHub
/// OAuth token.
@MainActor
final class AutopilotService {

    enum ServiceError: LocalizedError {
        case notAuthenticated
        case invalidResponse
        case apiError(Int, String)
        case decodingError(String)

        var errorDescription: String? {
            switch self {
            case .notAuthenticated:
                return "Not signed in. Please sign in with rxlab."
            case .invalidResponse:
                return "Received an invalid response from Flowcy."
            case .apiError(let code, let detail):
                return "Flowcy error (\(code)): \(detail)"
            case .decodingError(let detail):
                return "Failed to decode Flowcy response: \(detail)"
            }
        }
    }

    private let rxAuth: RxAuthService
    private let logger = Logger(subsystem: "com.claudework", category: "AutopilotService")
    private let session: URLSession = .shared

    init(rxAuth: RxAuthService) {
        self.rxAuth = rxAuth
    }

    var baseURL: URL {
        let override = Bundle.main.object(forInfoDictionaryKey: "AutopilotBaseURL") as? String
        if let override, !override.isEmpty, let url = URL(string: override) {
            return url
        }
        return URL(string: "https://www.flowcy.dev")!
    }

    private var flowcyServer: URL {
        #if DEBUG
        URL(string: "http://localhost:3000")!
        #else
        baseURL
        #endif
    }

    #if os(macOS)
    private func browserLinkURL(_ id: UUID) -> URL {
        flowcyServer.appendingPathComponent("api/v1/runtimes/links/\(id.uuidString.lowercased())")
    }

    /// A browser's request to chat with one of this account's computers.
    func browserLink(_ id: UUID) async throws -> BrowserLinkRequest {
        try await get(url: browserLinkURL(id), cachePolicy: .reloadIgnoringLocalCacheData)
    }

    /// Delivers a pairing link sealed for the browser. Flowcy accepts one answer per request.
    func answerBrowserLink(_ id: UUID, with envelope: Envelope) async throws {
        let _: Ignored = try await post(url: browserLinkURL(id), body: envelope)
    }

    #endif

    func authorizeRuntimeGitHub(_ repository: String) async throws -> RuntimeGitCredential {
        struct Access: Decodable {
            let token: String
            let expiresAt: TimeInterval
            let appGrant: String
        }
        do {
            let access: Access = try await post(url: flowcyServer.appendingPathComponent("api/v1/rxcode/github-access"),
                                                body: ["repository": repository])
            return RuntimeGitCredential(username: "x-access-token", password: access.token,
                                        appGrant: access.appGrant, expiresAt: access.expiresAt)
        } catch ServiceError.apiError(403, _) {
            throw RuntimeFailure("Check that the Flowcy GitHub App is installed for this repository with write access to Contents and Pull requests.")
        } catch ServiceError.notAuthenticated {
            throw RuntimeFailure("Sign in to Flowcy to use the GitHub App.")
        } catch is ServiceError {
            throw RuntimeFailure("Flowcy couldn’t authorize this repository. Try again or choose a personal access token.")
        }
    }

    /// `GET /api/v1/repos` — live, paginated list of GitHub repos accessible
    /// via the signed-in user's GitHub App installations. Server caches the
    /// full deduped list for 60s; pagination + search filter happen on top of
    /// that cached snapshot, so passing `search` does not trigger a fresh
    /// fan-out to GitHub.
    func listRepositories(
        search: String? = nil,
        cursor: String? = nil,
        perPage: Int? = nil,
        refresh: Bool = false
    ) async throws -> AutopilotRepoListResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/v1/repos"), resolvingAgainstBaseURL: false)
        var items: [URLQueryItem] = []
        if refresh {
            items.append(URLQueryItem(name: "refresh", value: "1"))
        }
        if let cursor, !cursor.isEmpty {
            items.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if let perPage {
            items.append(URLQueryItem(name: "perPage", value: String(perPage)))
        }
        if let trimmed = search?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            items.append(URLQueryItem(name: "search", value: trimmed))
        }
        if !items.isEmpty {
            components?.queryItems = items
        }
        guard let url = components?.url else {
            throw ServiceError.invalidResponse
        }
        return try await get(url: url)
    }

    /// `GET /api/v1/installations/precheck` — tiny probe used to decide
    /// whether to surface the "Install GitHub App" CTA before paying the
    /// full installation/repo fetch cost.
    func precheckInstallations() async throws -> AutopilotPrecheckResponse {
        let url = baseURL.appendingPathComponent("/api/v1/installations/precheck")
        return try await get(url: url)
    }

    /// `GET /api/v1/installations` — full list of GitHub App installations
    /// owned by the signed-in user.
    func listInstallations() async throws -> [AutopilotInstallation] {
        let url = baseURL.appendingPathComponent("/api/v1/installations")
        return try await get(url: url)
    }

    /// `GET /api/v1/installations/install-url` — returns a GitHub App
    /// install URL with a signed `state` JWT so the callback can attribute
    /// the new installation back to the rxauth user that initiated it.
    func installUrl() async throws -> AutopilotInstallUrlResponse {
        let url = baseURL.appendingPathComponent("/api/v1/installations/install-url")
        return try await get(url: url)
    }

    /// `POST /api/v1/ci-status/batch` — given a set of repo+branch lookups,
    /// returns the current aggregated GitHub Actions status for each (overall
    /// state, the latest run per workflow, and the failing ones). CI data is
    /// synced into autopilot via GitHub webhooks, so this never touches
    /// api.github.com.
    func batchCIStatus(_ repos: [CIStatusQuery]) async throws -> CIStatusBatchResponse {
        let url = baseURL.appendingPathComponent("/api/v1/ci-status/batch")
        return try await post(url: url, body: CIStatusBatchRequest(repos: repos))
    }

    /// `POST /api/v1/pull-requests` — open a pull request for `head` → `base`
    /// (base defaults to the repo's default branch when nil) via the signed-in
    /// user's GitHub App installation. The head branch must already be pushed.
    func createPullRequest(_ request: CreatePullRequestRequest) async throws -> CreatePullRequestResponse {
        let url = baseURL.appendingPathComponent("/api/v1/pull-requests")
        return try await post(url: url, body: request)
    }

    #if os(macOS)
    func pullRequestRevisions(since cutoff: Date) async throws -> [ThreadPullRequestRevision] {
        struct Page: Decodable {
            struct Pagination: Decodable {
                let nextCursor: String?
            }
            let items: [ThreadPullRequestRevision]
            let pagination: Pagination?
        }
        let endpoint = baseURL.appendingPathComponent("/api/v1/pull-requests")
        var revisions: [ThreadPullRequestRevision] = []
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            var query = [URLQueryItem(name: "pageSize", value: "100")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page: Page = try await get(url: endpoint.appending(queryItems: query))
            revisions.append(contentsOf: page.items)
            guard let oldest = page.items.last?.updatedAt.date, oldest > cutoff else { break }
            if let next = page.pagination?.nextCursor, next == cursor { throw ServiceError.invalidResponse }
            cursor = page.pagination?.nextCursor
        } while cursor != nil
        return revisions
    }
    #endif

    // MARK: - Automation settings

    /// `GET /api/v1/automation/schema` — the JSON Schema + ui schema describing
    /// the autopilot automation settings form.
    func getAutomationSchema() async throws -> SchemaEnvelope {
        try await get(url: baseURL.appendingPathComponent("/api/v1/automation/schema"))
    }

    /// `GET /api/v1/preferences` — the user's saved automation settings values.
    func getPreferences() async throws -> PreferencesValues {
        try await get(url: baseURL.appendingPathComponent("/api/v1/preferences"))
    }

    /// `PUT /api/v1/preferences` — persist new automation settings values.
    @discardableResult
    func putPreferences(_ body: PreferencesValues) async throws -> PreferencesValues {
        try await send(method: "PUT", url: baseURL.appendingPathComponent("/api/v1/preferences"), body: body)
    }

    // MARK: - Repo setup templates

    /// `GET /api/v1/repo-setup/schema` — the JSON Schema + ui schema for a
    /// repo-setup template's merge settings.
    func getRepoSetupSchema() async throws -> SchemaEnvelope {
        try await get(url: baseURL.appendingPathComponent("/api/v1/repo-setup/schema"))
    }

    func listSetupTemplates() async throws -> RepoSetupTemplateList {
        try await get(url: baseURL.appendingPathComponent("/api/v1/repo-setup/templates"))
    }

    func getSetupTemplate(id: String) async throws -> RepoSetupTemplate {
        try await get(url: templateURL(id))
    }

    func createSetupTemplate(_ body: RepoSetupTemplateInput) async throws -> RepoSetupTemplate {
        try await send(method: "POST", url: baseURL.appendingPathComponent("/api/v1/repo-setup/templates"), body: body)
    }

    func updateSetupTemplate(id: String, _ body: RepoSetupTemplateInput) async throws -> RepoSetupTemplate {
        try await send(method: "PUT", url: templateURL(id), body: body)
    }

    func deleteSetupTemplate(id: String) async throws {
        let _: Ignored = try await send(method: "DELETE", url: templateURL(id))
    }

    /// Percent-encodes a template id into the `/repo-setup/templates/{id}` path.
    private func templateURL(_ id: String) -> URL {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        let encoded = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
        return baseURL.appendingPathComponent("/api/v1/repo-setup/templates/\(encoded)")
    }

    /// Native workflow history, job details, and logs share the account-scoped CI endpoint.
    func ciActivity<T: Decodable>(repository: String, parameters: [String: String] = [:]) async throws -> T {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw ServiceError.invalidResponse }
        var components = URLComponents(url: baseURL.appendingPathComponent("/api/v1/ci-status/runs"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "owner", value: String(parts[0])),
                                 URLQueryItem(name: "repo", value: String(parts[1]))]
            + parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw ServiceError.invalidResponse }
        return try await get(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    }

    // MARK: - Internal

    /// Sentinel for endpoints that return no decodable body (e.g. 204).
    private struct Ignored: Decodable {}

    private func get<T: Decodable>(url: URL, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) async throws -> T {
        try await performWithRetry { token in
            var request = URLRequest(url: url, cachePolicy: cachePolicy)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        }
    }

    private func post<Body: Encodable, T: Decodable>(url: URL, body: Body) async throws -> T {
        let payload: Data
        do {
            payload = try JSONEncoder().encode(body)
        } catch {
            throw ServiceError.decodingError(error.localizedDescription)
        }
        return try await performWithRetry { token in
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = payload
            return request
        }
    }

    /// Like `post`, but with an arbitrary HTTP method (PUT/POST) and a body.
    private func send<Body: Encodable, T: Decodable>(method: String, url: URL, body: Body) async throws -> T {
        let payload: Data
        do {
            payload = try JSONEncoder().encode(body)
        } catch {
            throw ServiceError.decodingError(error.localizedDescription)
        }
        return try await performWithRetry { token in
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = payload
            return request
        }
    }

    /// A bodyless request with an arbitrary HTTP method (DELETE).
    private func send<T: Decodable>(method: String, url: URL) async throws -> T {
        try await performWithRetry { token in
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        }
    }

    /// Sign the request with the current bearer, hit the network, and retry
    /// exactly once after a refresh if the server returned 401. A second 401
    /// posts `.rxAuthSessionExpired` so the UI can re-present sign-in.
    private func performWithRetry<T: Decodable>(_ build: (String) -> URLRequest) async throws -> T {
        guard let token = await rxAuth.accessToken() else {
            throw ServiceError.notAuthenticated
        }

        let request = build(token)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ServiceError.invalidResponse
        }

        if http.statusCode == 401 {
            // One silent refresh + retry. Force a refresh so the retry uses a
            // brand-new token: the cached one was just rejected, and its
            // keychain expiry may still look fresh. If that fails too, surface
            // the session-expired notification so the UI re-presents sign-in.
            guard let refreshed = await rxAuth.accessToken(forceRefresh: true) else {
                NotificationCenter.default.post(name: .rxAuthSessionExpired, object: nil)
                throw ServiceError.notAuthenticated
            }
            let retried = build(refreshed)
            let (data2, response2) = try await session.data(for: retried)
            guard let http2 = response2 as? HTTPURLResponse else {
                throw ServiceError.invalidResponse
            }
            if http2.statusCode == 401 {
                NotificationCenter.default.post(name: .rxAuthSessionExpired, object: nil)
                throw ServiceError.notAuthenticated
            }
            return try decode(data: data2, response: http2)
        }

        return try decode(data: data, response: http)
    }

    private func decode<T: Decodable>(data: Data, response: HTTPURLResponse) throws -> T {
        guard (200..<300).contains(response.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "no body"
            throw ServiceError.apiError(response.statusCode, body)
        }
        if T.self == Ignored.self {
            return Ignored() as! T
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ServiceError.decodingError(error.localizedDescription)
        }
    }
}

extension Notification.Name {
    /// Re-export RxAuthSwift's session-expired notification under the same
    /// name so call sites that don't import RxAuthSwift can subscribe.
    static let rxAuthSessionExpired = Notification.Name("rxAuthSessionExpired")
}
