import Foundation
import os

/// Read-only catalog and skill downloads shared by the local and paired runtime marketplaces.
public struct SkillMarketplaceClient: Sendable {
    private let logger = Logger(subsystem: "com.claudework", category: "SkillMarketplaceClient")
    private let load: @Sendable (URLRequest) async throws -> Data

    public init() {
        self.init { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            if (response as? HTTPURLResponse)?.statusCode == 404 { throw URLError(.fileDoesNotExist) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            return data
        }
    }

    init(load: @escaping @Sendable (URLRequest) async throws -> Data) {
        self.load = load
    }

    /// Source repositories to scan.
    private static let sourceRepos: [(owner: String, repo: String, defaultCategory: String)] = [
        ("anthropics", "claude-plugins-official", "official"),
        ("anthropics", "skills", "agent-skills"),
        ("anthropics", "knowledge-work-plugins", "knowledge-work"),
        ("anthropics", "financial-services-plugins", "financial-services"),
    ]
    private static let openAISkillsSource = MarketplaceSource(owner: "openai", repo: "skills")

    public static var builtInSources: [MarketplaceSource] {
        sourceRepos.map { MarketplaceSource(owner: $0.owner, repo: $0.repo) }
    }

    public func fetchCatalog(
        customSources: [MarketplaceCustomSource] = [], forceRefresh: Bool = false
    ) async -> [MarketplacePlugin] {
        var allPlugins: [MarketplacePlugin] = []

        await withTaskGroup(of: [MarketplacePlugin].self) { group in
            group.addTask {
                await self.fetchOpenAISkills(forceRefresh: forceRefresh)
            }
            let repoSources = Self.sourceRepos.map {
                (source: MarketplaceSource(owner: $0.owner, repo: $0.repo), defaultCategory: $0.defaultCategory)
            } + customSources.map {
                (source: $0.source, defaultCategory: $0.defaultCategory)
            }

            for source in repoSources {
                group.addTask {
                    await self.fetchRepoPlugins(
                        source: source.source,
                        defaultCategory: source.defaultCategory,
                        forceRefresh: forceRefresh
                    )
                }
            }
            for await plugins in group {
                allPlugins.append(contentsOf: plugins)
            }
        }

        allPlugins.sort { $0.catalogName.localizedCaseInsensitiveCompare($1.catalogName) == .orderedAscending }

        return allPlugins
    }

    /// A manual refresh must bypass URLSession's cache as well as our catalog TTL.
    private func catalogRequest(url: URL, forceRefresh: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        if forceRefresh {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        return request
    }

    private func fetchOpenAISkills(forceRefresh: Bool) async -> [MarketplacePlugin] {
        do {
            let names = try await directories(
                source: Self.openAISkillsSource, path: "skills/.curated", forceRefresh: forceRefresh
            )
            var skills: [MarketplacePlugin] = []
            await withTaskGroup(of: MarketplacePlugin?.self) { group in
                for name in names {
                    group.addTask { await self.fetchOpenAISkill(named: name, forceRefresh: forceRefresh) }
                }
                for await skill in group {
                    if let skill { skills.append(skill) }
                }
            }
            return skills
        } catch {
            logger.warning("Failed to fetch OpenAI skills catalog: \(error.localizedDescription)")
            return []
        }
    }

    private func fetchOpenAISkill(named name: String, forceRefresh: Bool) async -> MarketplacePlugin? {
        let path = "skills/.curated/\(name)"
        guard let instructions = await fetchRawSkillInstructions(source: Self.openAISkillsSource, path: path, forceRefresh: forceRefresh) else {
            return nil
        }

        let metadata = parseSkillMetadata(instructions)
        return MarketplacePlugin(
            name: metadata.name ?? name,
            description: metadata.description ?? "",
            author: "OpenAI",
            category: "codex-curated",
            homepage: "https://github.com/openai/skills/tree/main/\(path)",
            marketplace: "openai-skills-curated",
            marketplaceSource: Self.openAISkillsSource,
            sourceType: .agentSkill,
            skillPaths: [path]
        )
    }

    // MARK: - Fetch Repository

    private func fetchRepoPlugins(
        source: MarketplaceSource, defaultCategory: String, forceRefresh: Bool
    ) async -> [MarketplacePlugin] {
        do {
            let data = try await download(source, path: ".claude-plugin/marketplace.json", forceRefresh: forceRefresh)
            return parseMarketplaceCatalog(data: data, source: source, defaultCategory: defaultCategory)
        } catch {
            logger.warning("Failed to fetch catalog from \(source.codexSource, privacy: .public): \(error.localizedDescription)")
            return []
        }
    }

    // MARK: - Parse Catalog

    public func parseMarketplaceCatalog(data: Data, source: MarketplaceSource, defaultCategory: String) -> [MarketplacePlugin] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let marketplaceName = json["name"] as? String,
              let plugins = json["plugins"] as? [[String: Any]] else {
            return []
        }

        let ownerInfo = json["owner"] as? [String: Any]
        let defaultAuthor = ownerInfo?["name"] as? String ?? source.owner

        let marketplaceSource = source

        return plugins.compactMap { entry -> MarketplacePlugin? in
            guard let name = entry["name"] as? String else { return nil }

            let description = entry["description"] as? String ?? ""
            let category = entry["category"] as? String ?? defaultCategory
            let homepage = entry["homepage"] as? String ?? ""

            // author: string or { "name": "..." } object
            let author: String
            if let authorDict = entry["author"] as? [String: Any] {
                author = authorDict["name"] as? String ?? defaultAuthor
            } else if let authorStr = entry["author"] as? String {
                author = authorStr
            } else {
                author = defaultAuthor
            }

            // Parse source: string (local path) or object (url/git-subdir)
            let sourceType: MarketplacePlugin.SourceType
            let skillPaths: [String]

            if let skills = entry["skills"] as? [String], !skills.isEmpty {
                // skills repository: bundle format
                sourceType = .skillsBundle
                skillPaths = skills
            } else if let sourceDict = entry["source"] as? [String: Any] {
                // Object form: {"source": "url", "url": "..."} or {"source": "git-subdir", ...}
                let sourceStr = sourceDict["source"] as? String ?? "url"
                sourceType = MarketplacePlugin.SourceType(rawValue: sourceStr) ?? .url
                skillPaths = []
            } else {
                // String form: local path such as "./plugins/name"
                sourceType = .local
                skillPaths = []
            }

            return MarketplacePlugin(
                name: name,
                description: description,
                author: author,
                category: category,
                homepage: homepage,
                marketplace: marketplaceName,
                marketplaceSource: marketplaceSource,
                sourceType: sourceType,
                skillPaths: skillPaths,
                sourcePath: entry["source"] as? String
            )
        }
    }

    /// Runtime skills are standing instructions. Never substitute the catalog summary,
    /// truncate the instructions or silently install only part of a bundle.
    public func instructions(for plugin: MarketplacePlugin) async throws -> String {
        guard let source = plugin.marketplaceSource else { throw InstructionError.unsupported }
        var paths = plugin.skillPaths
        if paths.isEmpty, plugin.sourceType == .local, let root = plugin.sourcePath {
            let folder = root + "/skills"
            do {
                let names = try await directories(source: source, path: folder, forceRefresh: true)
                paths = names.sorted().map { folder + "/" + $0 }
            } catch URLError.fileDoesNotExist {
                throw InstructionError.unsupported
            }
        }
        guard !paths.isEmpty else { throw InstructionError.unsupported }

        var instructions = ""
        for path in paths {
            try Task.checkCancellation()
            guard let text = await fetchRawSkillInstructions(source: source, path: path, forceRefresh: true),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.contains("\0") else {
                try Task.checkCancellation()
                throw InstructionError.unavailable(path)
            }
            if !instructions.isEmpty { instructions += "\n\n" }
            guard instructions.utf8.count + text.utf8.count <= 64_000 else {
                throw InstructionError.tooLarge
            }
            instructions += text
        }
        return instructions
    }

    enum InstructionError: LocalizedError, Equatable {
        case unsupported
        case unavailable(String)
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .unsupported: "This plugin does not publish skill instructions for remote runtimes."
            case .unavailable(let path): "Could not load SKILL.md from \(path). Check the source and try again."
            case .tooLarge: "This skill exceeds the runtime limit of 64,000 bytes."
            }
        }
    }

    public func fetchRawSkillInstructions(
        source: MarketplaceSource, path: String, forceRefresh: Bool = false
    ) async -> String? {
        do {
            let data = try await download(source, path: path + "/SKILL.md", forceRefresh: forceRefresh)
            return String(data: data, encoding: .utf8)
        } catch {
            logger.warning("Failed to fetch skill instructions: \(error.localizedDescription)")
            return nil
        }
    }

    private func directories(source: MarketplaceSource, path: String, forceRefresh: Bool) async throws -> [String] {
        struct Entry: Decodable {
            let name: String
            let type: String
        }
        let directory = try relativePath(path)
        let url = URL(string: "https://api.github.com/repos")!
            .appending(path: "\(source.owner)/\(source.repo)/contents/\(directory)")
            .appending(queryItems: [URLQueryItem(name: "ref", value: ref(for: source))])
        let data = try await load(catalogRequest(url: url, forceRefresh: forceRefresh))
        return try JSONDecoder().decode([Entry].self, from: data).compactMap { $0.type == "dir" ? $0.name : nil }
    }

    private func download(_ source: MarketplaceSource, path: String, forceRefresh: Bool) async throws -> Data {
        let file = try relativePath(path)
        let url = URL(string: "https://raw.githubusercontent.com")!
            .appending(path: "\(source.owner)/\(source.repo)/\(ref(for: source))/\(file)")
        return try await load(catalogRequest(url: url, forceRefresh: forceRefresh))
    }

    private func relativePath(_ path: String) throws -> String {
        let components = path.split(separator: "/").filter { $0 != "." }
        guard !components.contains(".."), !path.contains("://") else { throw InstructionError.unsupported }
        return components.joined(separator: "/")
    }

    private func ref(for source: MarketplaceSource) -> String {
        guard let ref = source.ref, !ref.isEmpty else { return "main" }
        return ref
    }

    private func parseSkillMetadata(_ text: String) -> (name: String?, description: String?) {
        guard text.hasPrefix("---"),
              let end = text.dropFirst(3).range(of: "---") else {
            return (nil, nil)
        }

        let frontMatter = text[text.index(text.startIndex, offsetBy: 3)..<end.lowerBound]
        var name: String?
        var description: String?
        for rawLine in frontMatter.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("name:") {
                name = cleanYAMLScalar(String(line.dropFirst("name:".count)))
            } else if line.hasPrefix("description:") {
                description = cleanYAMLScalar(String(line.dropFirst("description:".count)))
            }
        }
        return (name, description)
    }

    private func cleanYAMLScalar(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2,
           let first = trimmed.first,
           let last = trimmed.last,
           (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            trimmed.removeFirst()
            trimmed.removeLast()
        }
        return trimmed
    }
}
