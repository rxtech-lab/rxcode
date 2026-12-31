import Foundation
import RxCodeCore
import os

/// Fetches skill/plugin catalogs and keeps RxCode-owned install state.
/// Provider-specific config is materialized at launch time where possible.
actor MarketplaceService {

    private let logger = Logger(subsystem: "com.claudework", category: "MarketplaceService")
    enum CustomSourceError: LocalizedError {
        case invalidGitHubURL
        case duplicateSource

        var errorDescription: String? {
            switch self {
            case .invalidGitHubURL:
                return "Enter a GitHub repository URL such as https://github.com/owner/repo."
            case .duplicateSource:
                return "This Git source is already included."
            }
        }
    }

    /// Cached catalog with TTL.
    private var cachedCatalog: [MarketplacePlugin] = []
    private var cacheDate: Date?
    private let cacheTTL: TimeInterval = 300 // 5 minutes
    private let configURL: URL

    init(baseURL: URL = AppSupport.bundleScopedURL) {
        self.configURL = baseURL.appendingPathComponent("skills.json")
    }

    private let client = SkillMarketplaceClient()

    // MARK: - Fetch Catalog

    func fetchCatalog(forceRefresh: Bool = false) async -> [MarketplacePlugin] {
        #if DEBUG
        if ReminderRecording.enabled { return [Self.reminderSkill] }
        #endif
        if !forceRefresh,
           let cacheDate,
           Date().timeIntervalSince(cacheDate) < cacheTTL,
           !cachedCatalog.isEmpty {
            return cachedCatalog
        }

        let allPlugins = await client.fetchCatalog(customSources: loadCustomSources(), forceRefresh: forceRefresh)
        cachedCatalog = allPlugins
        cacheDate = Date()

        logger.info("Fetched \(allPlugins.count) plugins from marketplace")
        return allPlugins
    }

    func parseMarketplaceCatalog(data: Data, source: MarketplaceSource, defaultCategory: String) -> [MarketplacePlugin] {
        client.parseMarketplaceCatalog(data: data, source: source, defaultCategory: defaultCategory)
    }

    // MARK: - Custom Git Sources

    func customSources() -> [MarketplaceCustomSource] {
        loadCustomSources()
    }

    func addCustomGitSource(url rawURL: String, ref rawRef: String? = nil) throws -> MarketplaceCustomSource {
        let source = try parseGitHubSource(url: rawURL, ref: rawRef)
        let normalizedSource = MarketplaceCustomSource(source: source)
        var config = try loadConfig()

        let builtInSources = SkillMarketplaceClient.builtInSources
        if builtInSources.contains(where: { sameSource($0, source) }) ||
            config.customSources.contains(where: { sameSource($0.source, source) }) {
            throw CustomSourceError.duplicateSource
        }

        config.customSources.append(normalizedSource)
        try saveConfig(config)
        cachedCatalog = []
        cacheDate = nil
        return normalizedSource
    }

    func removeCustomGitSource(_ source: MarketplaceCustomSource) throws {
        var config = try loadConfig()
        config.customSources.removeAll { $0.id == source.id }
        try saveConfig(config)
        cachedCatalog = []
        cacheDate = nil
    }

    private func loadCustomSources() -> [MarketplaceCustomSource] {
        (try? loadConfig().customSources) ?? []
    }

    private func parseGitHubSource(url rawURL: String, ref rawRef: String?) throws -> MarketplaceSource {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = rawRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitRef = ref?.isEmpty == false ? ref : nil

        if let match = regexMatch(trimmed, #"^git@github\.com:([^/\s]+)/([^/\s]+?)(?:\.git)?/?$"#) {
            return MarketplaceSource(owner: match[0], repo: match[1], ref: explicitRef)
        }

        if let match = regexMatch(trimmed, #"^https?://github\.com/([^/\s]+)/([^/\s]+?)(?:\.git)?/?$"#) {
            return MarketplaceSource(owner: match[0], repo: match[1], ref: explicitRef)
        }

        if let match = regexMatch(trimmed, #"^https?://github\.com/([^/\s]+)/([^/\s]+)/tree/([^/\s]+)(?:/.*)?$"#) {
            return MarketplaceSource(owner: match[0], repo: match[1], ref: explicitRef ?? match[2])
        }

        if let match = regexMatch(trimmed, #"^([^/\s]+)/([^/\s@]+)(?:@([^/\s]+))?$"#) {
            let parsedRef = match.count > 2 && !match[2].isEmpty ? match[2] : nil
            return MarketplaceSource(owner: match[0], repo: match[1], ref: explicitRef ?? parsedRef)
        }

        throw CustomSourceError.invalidGitHubURL
    }

    private func regexMatch(_ value: String, _ pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = regex.firstMatch(in: value, range: range),
              match.range.location != NSNotFound else {
            return nil
        }
        return (1..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            guard range.location != NSNotFound,
                  let swiftRange = Range(range, in: value) else {
                return ""
            }
            return String(value[swiftRange])
        }
    }

    private func sameSource(_ lhs: MarketplaceSource, _ rhs: MarketplaceSource) -> Bool {
        lhs.owner.lowercased() == rhs.owner.lowercased() &&
            lhs.repo.lowercased() == rhs.repo.lowercased() &&
            normalizedRef(lhs.ref) == normalizedRef(rhs.ref)
    }

    private func normalizedRef(_ ref: String?) -> String {
        let trimmed = ref?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed! : "main"
    }

    // MARK: - Installation

    #if DEBUG
    private static let reminderSkill = MarketplacePlugin(
        name: "reminder-testing", description: ReminderRecording.skill, author: "Reminder Release",
        category: "development", homepage: "", marketplace: "Reminder Release", sourceType: .local, skillPaths: [])

    func seedReminderTestingSkill() throws {
        let skill = Self.reminderSkill
        var config = try loadConfig()
        config.plugins.removeAll { $0.id == skill.id }
        config.plugins.append(MarketplacePluginRecord(name: skill.name, marketplace: skill.marketplace,
                                                      summary: skill.description, category: skill.category, marketplaceSource: nil,
                                                      sourceType: .local, instructions: ReminderRecording.skill))
        try saveConfig(config)
    }
    #endif

    /// Retrieve installed plugin names from RxCode state, plus legacy Claude installs.
    func installedPluginNames() async -> Set<String> {
        var names = Set((try? loadConfig().plugins.map(\.name)) ?? [])
        #if DEBUG
        if ReminderRecording.enabled { return names }
        #endif
        names.formUnion(await installedClaudePluginNames())
        return names
    }

    private func installedClaudePluginNames() async -> Set<String> {
        let (output, exitCode) = await runCLI(["plugin", "list", "--json"])
        guard exitCode == 0,
              let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return installedClaudePluginNamesFromDisk()
        }
        return Set(json.compactMap { $0["name"] as? String })
    }

    private func installedClaudePluginNamesFromDisk() -> Set<String> {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        var names: Set<String> = []
        for dir in ["\(home)/.claude/plugins", "\(home)/.claude/skills"] {
            if let entries = try? fm.contentsOfDirectory(atPath: dir) {
                names.formUnion(entries.filter { !$0.hasPrefix(".") })
            }
        }
        return names
    }

    func importInstalledPlugins(catalog: [MarketplacePlugin], installedNames: Set<String>) async {
        do {
            var config = try loadConfig()
            var changed = false
            for plugin in catalog where installedNames.contains(plugin.name) {
                if let index = config.plugins.firstIndex(where: { $0.id == plugin.id }) {
                    var shouldFetchInstructions = config.plugins[index].instructions == nil
                    if config.plugins[index].summary != plugin.description {
                        config.plugins[index].summary = plugin.description
                        changed = true
                    }
                    if config.plugins[index].category != plugin.category {
                        config.plugins[index].category = plugin.category
                        changed = true
                    }
                    if config.plugins[index].marketplaceSource != plugin.marketplaceSource {
                        config.plugins[index].marketplaceSource = plugin.marketplaceSource
                        changed = true
                    }
                    if config.plugins[index].sourceType != plugin.sourceType {
                        config.plugins[index].sourceType = plugin.sourceType
                        changed = true
                    }
                    if config.plugins[index].skillPaths != plugin.skillPaths {
                        config.plugins[index].skillPaths = plugin.skillPaths
                        shouldFetchInstructions = true
                        changed = true
                    }
                    if shouldFetchInstructions,
                       let instructions = await skillInstructions(for: plugin) {
                        config.plugins[index].instructions = instructions
                        changed = true
                    }
                } else {
                    config.plugins.append(MarketplacePluginRecord(
                        name: plugin.name,
                        marketplace: plugin.marketplace,
                        summary: plugin.description,
                        category: plugin.category,
                        marketplaceSource: plugin.marketplaceSource,
                        sourceType: plugin.sourceType,
                        skillPaths: plugin.skillPaths,
                        instructions: await skillInstructions(for: plugin)
                    ))
                    changed = true
                }
            }

            if changed {
                try saveConfig(config)
            }
        } catch {
            logger.warning("Failed to import installed marketplace plugins: \(error.localizedDescription)")
        }
    }

    /// Install into RxCode-owned state and mirror to Claude Code when available.
    func installPlugin(_ plugin: MarketplacePlugin) async throws {
        var config = try loadConfig()
        let instructions = await skillInstructions(for: plugin)
        let record = MarketplacePluginRecord(
            name: plugin.name,
            marketplace: plugin.marketplace,
            summary: plugin.description,
            category: plugin.category,
            marketplaceSource: plugin.marketplaceSource,
            sourceType: plugin.sourceType,
            skillPaths: plugin.skillPaths,
            instructions: instructions
        )

        if let index = config.plugins.firstIndex(where: { $0.id == record.id }) {
            config.plugins[index].isGloballyEnabled = true
            config.plugins[index].enabledProviders = Set(AgentProvider.allCases)
            config.plugins[index].marketplaceSource = plugin.marketplaceSource
            config.plugins[index].summary = plugin.description
            config.plugins[index].category = plugin.category
            config.plugins[index].sourceType = plugin.sourceType
            config.plugins[index].skillPaths = plugin.skillPaths
            config.plugins[index].instructions = instructions
        } else {
            config.plugins.append(record)
        }
        try saveConfig(config)

        let installArg = "\(plugin.name)@\(plugin.marketplace)"
        let (_, exitCode) = await runCLI(["plugin", "install", installArg])
        if exitCode != 0 {
            logger.warning("Claude plugin mirror install failed for \(installArg, privacy: .public)")
        }
        logger.info("Installed skill: \(plugin.name, privacy: .public) from \(plugin.marketplace, privacy: .public)")
    }

    /// Remove from RxCode-owned state and mirror to Claude Code when available.
    func uninstallPlugin(_ plugin: MarketplacePlugin) async throws {
        var config = try loadConfig()
        config.plugins.removeAll { $0.id == plugin.id || $0.name == plugin.name }
        try saveConfig(config)

        let (_, exitCode) = await runCLI(["plugin", "uninstall", plugin.name])
        if exitCode != 0 {
            logger.warning("Claude plugin mirror uninstall failed for \(plugin.name, privacy: .public)")
        }
        logger.info("Uninstalled skill: \(plugin.name, privacy: .public)")
    }

    func codexConfigOverrides() async -> [String] {
        do {
            let config = try loadConfig()
            let records = config.plugins
                .filter { $0.isEnabled(for: .codex) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            var pairs: [String] = []
            var emittedMarketplaces: Set<String> = []

            for record in records {
                if let source = record.marketplaceSource,
                   !emittedMarketplaces.contains(record.marketplace) {
                    emittedMarketplaces.insert(record.marketplace)
                    let marketplaceKey = "marketplaces.\(tomlKey(record.marketplace))"
                    // Codex's `source_type` enum only accepts `git` or `local`.
                    pairs += ["-c", "\(marketplaceKey).source_type=\(tomlString("git"))"]
                    pairs += ["-c", "\(marketplaceKey).source=\(tomlString(source.codexSource))"]
                }

                let pluginId = "\(record.name)@\(record.marketplace)"
                pairs += ["-c", "plugins.\(tomlKey(pluginId)).enabled=true"]
            }
            if !pairs.isEmpty {
                pairs = ["--enable", "plugins"] + pairs
            }
            return pairs
        } catch {
            logger.warning("Failed to build Codex skill overrides: \(error.localizedDescription)")
            return []
        }
    }

    func promptContext(for provider: AgentProvider) -> String {
        var names = [PetLookSkill.name]
        do {
            let records = try enabledSkillRecords(for: provider)
            let lookupNames = records.flatMap { Set([$0.name, $0.skillName]) }
            let counts: [String: Int] = lookupNames.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            let builtInNames = [PetLookSkill.name, DocsSkill.name, ReleaseSkill.name]
            names += records.map { record in
                let skill = record.skillName
                if counts[skill] == 1, !builtInNames.contains(skill) {
                    return skill
                }
                return record.id
            }
        } catch {
            logger.warning("Failed to build skill prompt context: \(error.localizedDescription)")
        }
        return "# Flowcy skills (use ide__skill_get before use)\n" + names.sorted().joined(separator: ", ")
    }

    func skillContent(named name: String, for provider: AgentProvider) async throws -> String {
        switch name {
        case PetLookSkill.name: return try PetLookSkill.instructions()
        case DocsSkill.name: return DocsSkill.systemPrompt
        case ReleaseSkill.name: return ReleaseSkill.systemPrompt
        default: break
        }

        let records = try enabledSkillRecords(for: provider)
        let plugins = records.filter { $0.name == name }
        let matches = plugins.isEmpty ? records.filter { $0.skillName == name } : plugins
        guard let record = records.first(where: { $0.id == name }) ?? (matches.count == 1 ? matches.first : nil) else {
            if matches.count > 1 {
                let names = matches.map(\.id).sorted().joined(separator: ", ")
                throw IDEToolError.invalidArguments("Several skills are named '\(name)'. Choose one of: \(names).")
            }
            throw IDEToolError.invalidArguments("No enabled Flowcy skill named '\(name)'.")
        }
        if let instructions = record.instructions, !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return instructions
        }
        if let source = record.marketplaceSource {
            for path in record.skillPaths ?? [] {
                if let instructions = await client.fetchRawSkillInstructions(source: source, path: path) {
                    return instructions
                }
            }
        }
        if let summary = record.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Full instructions are unavailable for '\(name)'. Skill description:\n\(summary)"
        }
        throw IDEToolError.handlerFailed("Full instructions are unavailable for '\(name)'.")
    }

    func installedSkillRecords() throws -> [MarketplacePluginRecord] {
        try loadConfig().plugins
    }

    private func enabledSkillRecords(for provider: AgentProvider) throws -> [MarketplacePluginRecord] {
        try loadConfig().plugins.filter { $0.isEnabled(for: provider) }
    }

    private func skillInstructions(for plugin: MarketplacePlugin) async -> String? {
        guard let source = plugin.marketplaceSource else { return nil }
        for path in plugin.skillPaths {
            if let instructions = await client.fetchRawSkillInstructions(source: source, path: path) {
                return instructions
            }
        }
        return nil
    }

    // MARK: - RxCode Config

    private func loadConfig() throws -> MarketplacePluginConfiguration {
        let fm = FileManager.default
        try fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard fm.fileExists(atPath: configURL.path) else {
            return MarketplacePluginConfiguration()
        }
        let data = try Data(contentsOf: configURL)
        return try JSONDecoder().decode(MarketplacePluginConfiguration.self, from: data)
    }

    private func saveConfig(_ config: MarketplacePluginConfiguration) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configURL, options: [.atomic])
    }

    // MARK: - Errors

    enum MarketplaceError: LocalizedError {
        case installFailed(String)
        case uninstallFailed(String)

        var errorDescription: String? {
            switch self {
            case .installFailed(let name): return "Plugin installation failed: \(name)"
            case .uninstallFailed(let name): return "Plugin uninstallation failed: \(name)"
            }
        }
    }
}
