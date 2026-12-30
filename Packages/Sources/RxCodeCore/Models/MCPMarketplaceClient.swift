import Foundation

public struct MCPMarketplaceClient: Sendable {
    let baseURL: URL
    let session: URLSession

    public init(baseURL: URL = URL(string: "https://www.flowcy.dev/api/v1/mcp-marketplace")!,
                session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public struct Page: Decodable, Sendable {
        public struct Pagination: Decodable, Sendable { public let nextCursor: String? }
        public let items: [Summary]
        public let pagination: Pagination
    }

    public struct Summary: Decodable, Identifiable, Sendable {
        public let id: String
        public let slug: String
        public let title: String
        public let category: String
        public let publisher: String?
        public let iconUrl: String?
    }

    public struct Entry: Decodable, Sendable {
        public struct Config: Decodable, Sendable {
            public let serverName: String?
            public let url: String?
            public let headers: [String: String]?
            public let command: String?
            public let args: [String]?
            public let env: [String: String]?
            public let cwd: String?
            public let defaultScope: MCPScope?
        }

        struct AuthConfig: Decodable, Sendable {
            struct APIKey: Decodable, Sendable {
                let placement: Field.Target?
                let headerName: String?
                let headerPrefix: String?
                let envVar: String?
                let queryParam: String?
                let keyUrl: String?
                let instructions: String?
            }

            struct Bearer: Decodable, Sendable {
                let bearerTokenEnvVar: String?
                let headerName: String?
                let keyUrl: String?
                let instructions: String?
            }

            public let oauth: MCPMarketplaceMetadata.OAuth?
            public let apiKey: APIKey?
            public let bearer: Bearer?
            public let fields: [Field]?
            public let instructions: String?
        }

        public struct Screenshot: Decodable, Sendable {
            public let url: String
            public let caption: String?
        }

        public typealias Field = MCPMarketplaceMetadata.Field

        public let slug: String
        public let title: String
        public let description: String
        public let category: String
        public let publisher: String?
        public let iconUrl: String?
        public let screenshots: [Screenshot]
        public let homepageUrl: String?
        public let documentationUrl: String?
        public let repositoryUrl: String?
        public let transport: MCPTransport
        public let config: Config
        public let authType: String
        let authConfig: AuthConfig

        public var serverName: String { config.serverName ?? slug }

        public var fields: [Field] {
            var fields = authConfig.fields ?? []
            let field: Field?
            switch authType {
            case "api_key":
                let settings = authConfig.apiKey
                let target = settings?.placement ?? (transport == .stdio ? .env : .header)
                let key: String
                switch target {
                case .header: key = settings?.headerName ?? "X-API-Key"
                case .env: key = settings?.envVar ?? "API_KEY"
                case .query: key = settings?.queryParam ?? "api_key"
                case .arg: return fields
                }
                field = Field(key: key, label: "API Key", target: target, prefix: settings?.headerPrefix)
            case "bearer":
                if transport == .stdio {
                    field = Field(key: authConfig.bearer?.bearerTokenEnvVar ?? "BEARER_TOKEN",
                                  label: "Bearer Token", target: .env)
                } else {
                    field = Field(key: authConfig.bearer?.headerName ?? "Authorization",
                                  label: "Bearer Token", target: .header, prefix: "Bearer ")
                }
            default: field = nil
            }
            if let field, !fields.contains(where: { $0.id == field.id }) { fields.insert(field, at: 0) }
            var seen: Set<String> = []
            return fields.filter { seen.insert($0.id).inserted }
        }

        public func record(client: MCPMarketplaceClient) throws -> MCPServerRecord {
            guard !serverName.isEmpty, serverName != "rxcode-ide" else {
                throw Error.invalid("The marketplace entry has a reserved or missing server name.")
            }
            if transport == .stdio {
                guard let command = config.command, !command.isEmpty else {
                    throw Error.invalid("The marketplace entry is missing its launch command.")
                }
            } else {
                guard let endpoint = client.webURL(config.url), endpoint.fragment == nil else {
                    throw Error.invalid("The marketplace entry is missing a valid server URL.")
                }
                if authType != "none" || !fields.isEmpty { try MCPOAuthFlow.validate(endpoint) }
            }
            guard ["none", "oauth", "api_key", "bearer", "custom_headers", "env"].contains(authType),
                  authType != "oauth" || transport != .stdio,
                  fields.allSatisfy({ field in
                      transport == .stdio ? [.env, .arg].contains(field.target) : [.header, .query].contains(field.target)
                  }) else {
                throw Error.invalid("This marketplace authentication configuration is unsupported.")
            }
            var record = MCPServerRecord(name: serverName, transport: transport, url: config.url,
                                         command: config.command, args: config.args ?? [], env: config.env ?? [:],
                                         headers: config.headers ?? [:], cwd: config.cwd)
            record.marketplace = MCPMarketplaceMetadata(
                slug: slug, iconURL: client.assetURL(iconUrl), authType: authType,
                oauth: authConfig.oauth, fields: fields,
                instructions: authConfig.instructions ?? authConfig.apiKey?.instructions ?? authConfig.bearer?.instructions,
                keyURL: client.webURL(authConfig.apiKey?.keyUrl ?? authConfig.bearer?.keyUrl)
            )
            return record
        }
    }

    enum Error: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let message): message }
        }
    }

    public func page(search: String, cursor: String? = nil) async throws -> Page {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "search", value: search)]
        if let cursor { components.queryItems?.append(URLQueryItem(name: "cursor", value: cursor)) }
        guard let url = components.url else { throw Error.invalid("Invalid marketplace search.") }
        return try await get(url)
    }

    public func detail(slug: String) async throws -> Entry {
        struct Detail: Decodable, Sendable { let item: Entry }
        let response: Detail = try await get(baseURL.appendingPathComponent(slug))
        return response.item
    }

    public func assetURL(_ value: String?) -> URL? {
        guard let value else { return nil }
        if value.hasPrefix("/api/v1/mcp-marketplace/assets/"),
           var origin = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            origin.path = ""
            origin.query = nil
            origin.fragment = nil
            return origin.string.flatMap { webURL($0 + value) }
        }
        return webURL(value)
    }

    public func webURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value, encodingInvalidCharacters: false), let scheme = url.scheme,
              ["https", "http"].contains(scheme), url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func get<Response: Decodable>(_ url: URL) async throws -> Response {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw Error.invalid("Flowcy could not load the marketplace. Try again.")
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }
}
