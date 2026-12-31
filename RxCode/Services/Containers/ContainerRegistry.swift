import Foundation

/// A registry address must also be unambiguous as the first component of an image reference.
nonisolated struct RegistryEndpoint: Hashable, Sendable, Identifiable {
    static let docker = RegistryEndpoint("docker.io")!
    static let github = RegistryEndpoint("ghcr.io")!
    static let presets = [docker, github]

    let host: String
    var id: String { host }
    var name: String {
        switch self {
        case .docker: "Docker Hub"
        case .github: "GitHub Container Registry"
        default: host
        }
    }

    init?(_ value: String) {
        guard value.utf8.count <= 259,
              value.wholeMatch(of: /[A-Za-z0-9]+(?:(?:[.]|-+)[A-Za-z0-9]+)*(?::[0-9]+)?/) != nil,
              value.contains(".") || value.contains(":") || value.lowercased() == "localhost" else { return nil }
        let parts = value.split(separator: ":")
        guard parts[0].utf8.count <= 253,
              parts[0].split(separator: ".").allSatisfy({ $0.utf8.count <= 63 }) else { return nil }
        if parts.count == 2 {
            guard let port = UInt16(parts[1]), port > 0 else { return nil }
            host = parts[0].lowercased() + ":" + String(port)
        } else {
            host = value.lowercased()
        }
    }

    func qualifying(_ input: String) -> String {
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, Self(String(parts[0])) != nil { return host + "/" + parts[1] }
        return host + "/" + parts.joined(separator: "/")
    }

    static func all(custom: Set<Self>, logins: Set<Self>?) -> [Self] {
        presets + custom.union(logins ?? []).subtracting(presets).sorted { $0.host < $1.host }
    }
}

/// Registry-qualified references keep a custom default registry from changing the pull target.
nonisolated struct ContainerImageReference: Hashable, Sendable, Identifiable {
    let host: String
    let repository: String
    let version: String
    var pinned: Bool { version.hasPrefix("sha256:") }
    var id: String { "\(host)/\(repository)\(pinned ? "@" : ":")\(version)" }
    var title: String { host == "docker.io" ? repository : "\(host)/\(repository)" }

    init(rawHost: String, repository: String, version: String) {
        self.host = rawHost
        self.repository = repository
        self.version = version
    }

    init?(_ input: String) {
        var path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = path.lastIndex(of: "@") {
            version = String(path[path.index(after: at)...])
            guard version.wholeMatch(of: /sha256:[a-f0-9]{64}/) != nil else { return nil }
            path = String(path[..<at])
        } else if let colon = path.lastIndex(of: ":"), !path[colon...].contains("/") {
            version = String(path[path.index(after: colon)...])
            guard Self.isTag(version) else { return nil }
            path = String(path[..<colon])
        } else {
            version = "latest"
        }

        let first = String(path.prefix { $0 != "/" })
        if path.contains("/"), first.contains(".") || first.contains(":") || first.lowercased() == "localhost" {
            guard let endpoint = RegistryEndpoint(first) else { return nil }
            host = endpoint.host
            path.removeFirst(first.count + 1)
        } else {
            host = "docker.io"
        }
        guard path.utf8.count <= 255, path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
            $0.wholeMatch(of: /[a-z0-9]+(?:(?:[.]|__?|-+)[a-z0-9]+)*/) != nil
        }) else { return nil }
        repository = host == "docker.io" && !path.contains("/") ? "library/\(path)" : path
    }

    static func isTag(_ value: String) -> Bool {
        value.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}/) != nil
    }

    func tagged(_ tag: String) -> Self? { Self("\(host)/\(repository):\(tag)") }
}

nonisolated struct CatalogRepository: Identifiable, Sendable {
    let reference: ContainerImageReference
    let summary: String
    let pulls: Int
    let stars: Int
    var id: String { reference.id }
}

nonisolated struct RegistryManifest: Sendable {
    let digest: String?
    let platforms: [String]
    let variants: [String]
}

nonisolated struct ContainerServiceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

nonisolated protocol ContainerRegistry: Sendable {
    func browse(query: String, page: Int) async throws -> (items: [CatalogRepository], more: Bool)
    func readme(_ image: ContainerImageReference) async throws -> String?
    func tags(_ image: ContainerImageReference, page: Int) async throws -> (items: [String], more: Bool)
    func manifest(_ image: ContainerImageReference) async throws -> RegistryManifest
}

/// Public metadata only. Authenticated transfers go through the runtime's credential store.
actor OnlineContainerRegistry: ContainerRegistry {
    private let hub = "https://hub.docker.com/v2/"
    private let session = URLSession(configuration: .ephemeral)

    private struct Page<Item: Decodable>: Decodable {
        let results: [Item]
        let next: String?
    }

    private struct Repository: Decodable {
        let repo_name, name, namespace, short_description, description: String?
        let pull_count, star_count: Int?
    }

    private struct Tag: Decodable {
        let name: String
        let digest: String?
        let images: [Platform]?
    }

    private struct Platform: Decodable {
        let architecture, os, digest: String?
        var title: String? {
            guard let os, let architecture, os != "unknown", architecture != "unknown" else { return nil }
            return "\(os)/\(architecture)"
        }
    }

    private func fetch(_ path: String, accept: String = "application/json") async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: path) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200: return (data, http)
        case 401, 403: throw ContainerServiceError("This metadata is not public. Pull the image using the login saved in Registries.")
        case 404: throw ContainerServiceError("Repository or version not found.")
        case 429: throw ContainerServiceError("Registry rate limit reached. Try again later.")
        default: throw ContainerServiceError("Registry request failed (HTTP \(http.statusCode)).")
        }
    }

    func browse(query: String, page: Int) async throws -> (items: [CatalogRepository], more: Bool) {
        var url = URLComponents(string: hub + (query.isEmpty ? "repositories/library/" : "search/repositories/"))!
        url.queryItems = [
            .init(name: "page_size", value: query.isEmpty ? "100" : "30"),
            .init(name: "page", value: String(page)),
            .init(name: "query", value: query)
        ]
        let data = try await fetch(url.string!).0
        let result = try JSONDecoder().decode(Page<Repository>.self, from: data)
        var items = result.results.compactMap { row -> CatalogRepository? in
            let name = row.repo_name ?? "\(row.namespace ?? "library")/\(row.name ?? "")"
            guard let image = ContainerImageReference("docker.io/" + name) else { return nil }
            return CatalogRepository(reference: image, summary: row.short_description ?? row.description ?? "",
                                     pulls: row.pull_count ?? 0, stars: row.star_count ?? 0)
        }
        if query.isEmpty { items.sort { $0.pulls > $1.pulls } }
        return (items, result.next?.isEmpty == false)
    }

    func readme(_ image: ContainerImageReference) async throws -> String? {
        guard image.host == "docker.io" else { return nil }
        struct Detail: Decodable { let full_description: String? }
        let data = try await fetch(hub + "repositories/\(image.repository)/").0
        return try JSONDecoder().decode(Detail.self, from: data).full_description
    }

    func tags(_ image: ContainerImageReference, page: Int) async throws -> (items: [String], more: Bool) {
        if image.host == "docker.io" {
            let data = try await fetch(hub + "repositories/\(image.repository)/tags/?page_size=50&page=\(page)").0
            let result = try JSONDecoder().decode(Page<Tag>.self, from: data)
            return (result.results.map(\.name).filter(ContainerImageReference.isTag), result.next?.isEmpty == false)
        }
        struct Tags: Decodable { let tags: [String]? }
        let data = try await fetch("https://\(image.host)/v2/\(image.repository)/tags/list?n=100").0
        return (try JSONDecoder().decode(Tags.self, from: data).tags?.filter(ContainerImageReference.isTag) ?? [], false)
    }

    func manifest(_ image: ContainerImageReference) async throws -> RegistryManifest {
        if image.host == "docker.io" {
            guard !image.pinned else { return .init(digest: image.version, platforms: [], variants: []) }
            let data = try await fetch(hub + "repositories/\(image.repository)/tags/\(image.version)").0
            let tag = try JSONDecoder().decode(Tag.self, from: data)
            return .init(digest: tag.digest, platforms: Array(Set(tag.images?.compactMap(\.title) ?? [])).sorted(),
                         variants: tag.images?.compactMap(\.digest) ?? [])
        }
        struct Manifest: Decodable {
            struct Entry: Decodable { let platform: Platform?; let digest: String }
            let manifests: [Entry]?
        }
        let (data, http) = try await fetch("https://\(image.host)/v2/\(image.repository)/manifests/\(image.version)",
            accept: "application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json")
        let index = try JSONDecoder().decode(Manifest.self, from: data)
        return .init(digest: http.value(forHTTPHeaderField: "Docker-Content-Digest"),
                     platforms: Array(Set(index.manifests?.compactMap { $0.platform?.title } ?? [])).sorted(),
                     variants: index.manifests?.map(\.digest) ?? [])
    }
}
