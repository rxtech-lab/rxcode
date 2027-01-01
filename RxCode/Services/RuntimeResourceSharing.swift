import Foundation
import RuntimeProtocol
import RxCodeCore

/// Only this projection may leave the source service. No local records, tokens,
/// credential placeholders, disabled scopes or fallback descriptions are sent.
nonisolated struct RuntimeShareSource: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let kind: RuntimeResource.Kind
    let transport: RuntimeResource.MCPTransport?
    let content: String
    let problem: String?
    let needsFolder: Bool
    var revision: String { Data([transport?.rawValue ?? "skill", content].joined(separator: "\n").utf8).runtimeDigest }

    private init(_ id: String, _ name: String, _ kind: RuntimeResource.Kind, _ content: String = "",
                 transport: RuntimeResource.MCPTransport? = nil, problem: String? = nil, needsFolder: Bool = false) {
        self.id = Data(id.utf8).runtimeDigest
        let valid = Self.safeName(name)
        self.name = valid ? name : "Unsupported name"
        self.kind = kind
        self.transport = transport
        self.needsFolder = needsFolder
        self.problem = !valid ? "Use a short, portable resource name." : problem
        self.content = self.problem == nil ? content : ""
    }

    private static func safeName(_ name: String) -> Bool {
        name.range(of: #"\A[a-zA-Z0-9_-]{1,64}\z"#, options: .regularExpression) != nil &&
            name.range(of: #"(?i)(^sk-|^gh[pousr]_|^xox.|token|secret|password|api[-_]?key|[a-z0-9]{25})"#,
                       options: .regularExpression) == nil
    }

    static func unsafeText(_ text: String) -> Bool {
        text.contains("\0") || text.range(
            of: #"(?i)(bearer|token|credential|pass(word|phrase)|api[-_ ]?key|private[-_ ]?key|secret|authorization|cookie|sk-|gh[pousr]_|xox[baprs]-|AKIA[A-Z0-9]{16}|[a-z0-9_+=-]{32,}|localhost|127\.0\.0\.1|::1|rxcode[-_]ide|ide__|/Users/|/opt/homebrew|/Applications/|/private/|/tmp/|/home/|~/|\.\./|file:|https?://|\$\{?HOME)"#,
            options: .regularExpression) != nil
    }

    static func skill(_ record: MarketplacePluginRecord, for provider: RuntimeProvider) -> Self {
        let name = record.skillName
        func blocked(_ reason: String) -> Self { .init(record.id, name, .skill, problem: reason) }
        let local: AgentProvider = switch provider {
        case .codex: .codex
        case .claude: .claudeCode
        case .opencode, .acp: .acp
        }
        guard record.isEnabled(for: local) else { return blocked("Disabled for this client on the Mac.") }
        guard let text = record.instructions, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 64_000, !text.contains("\0") else {
            return blocked("Needs complete instructions up to 64,000 bytes.")
        }
        guard (record.skillPaths?.count ?? 0) <= 1, record.sourceType != .skillsBundle || record.skillPaths?.count == 1 else {
            return blocked("Multi-skill packages cannot be copied individually.")
        }
        guard !unsafeText(text) else {
            return blocked("May contain credentials or local dependencies. Review the skill on this Mac.")
        }
        let folder = text.range(of: #"(?i)([/\\]|\]\(|\b(scripts?|assets?|templates?|references?|resources?|companion)\b|\.(py|rb|js|ts|json|sh|md|toml|txt|ya?ml|html|css|csv|xml|svg|tmpl|jinja2?|mustache)\b|\$\{)"#,
                                options: .regularExpression) != nil
        return .init(record.id, name, .skill, text, needsFolder: folder)
    }

    static func server(_ record: MCPServerRecord, for provider: RuntimeProvider, authenticated: Bool) -> Self {
        let id = record.stableID?.uuidString ?? record.name
        func blocked(_ reason: String) -> Self { .init(id, record.name, .mcp, problem: reason) }
        guard record.isGloballyEnabled, record.projectOverrides.isEmpty, record.disabledAgentIDs?.isEmpty != false else {
            return blocked("This server has local project or agent restrictions.")
        }
        guard !authenticated, record.headers.isEmpty, record.env.isEmpty, record.bearerTokenEnvVar == nil,
              record.cwd == nil, record.marketplace?.credentialID == nil,
              record.marketplace?.oauth == nil, record.marketplace?.fields.isEmpty != false,
              (record.marketplace?.authType ?? "none") == "none" else {
            return blocked("Requires credentials, a working directory or custom settings.")
        }
        guard !["rxcode-ide", "rxcode_ide", "mcprouter"].contains(record.name.lowercased()) else {
            return blocked("This integration belongs on the Mac.")
        }

        switch record.transport {
        case .stdio:
            guard record.url == nil, let command = record.command, Self.safeName(command),
                  !command.hasPrefix("-"), !command.lowercased().contains("rxcode"),
                  !["open", "osascript", "xcrun", "xcodebuild", "pbpaste", "pbcopy"].contains(command.lowercased()),
                  record.args.isEmpty || record.args == ["--stdio"] else {
                return blocked("Use an executable name on the Linux PATH with no arguments or only --stdio.")
            }
            return .init(id, record.name, .mcp, ([command] + record.args).joined(separator: "\n"), transport: .stdio)
        case .http, .sse:
            let transport: RuntimeResource.MCPTransport = record.transport == .http ? .http : .sse
            guard transport.supports(provider) else { return blocked("Unsupported transport on this coding client.") }
            guard record.command == nil, record.args.isEmpty, let url = record.url,
                  let parts = URLComponents(string: url), let host = parts.host?.lowercased(),
                  parts.scheme == "https", parts.port == nil, parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil, ["", "/", "/mcp", "/sse"].contains(parts.percentEncodedPath),
                  host.utf8.count <= 253, host.range(of: #"\A(?:[a-z0-9-]+\.)+[a-z]{2,24}\z"#, options: .regularExpression) != nil,
                  host.split(separator: ".").allSatisfy({ Self.safeName(String($0)) }),
                  !["localhost", "internal", "local", "lan", "mcprouter.app"].contains(where: { host == $0 || host.hasSuffix("." + $0) }),
                  url == "https://" + host + parts.percentEncodedPath else {
                return blocked("Use a public HTTPS endpoint without credentials, custom paths or query parameters.")
            }
            return .init(id, record.name, .mcp, url, transport: transport)
        }
    }
}

extension MarketplaceService {
    func runtimeSkills(for provider: RuntimeProvider) throws -> [RuntimeShareSource] {
        try installedSkillRecords().map { .skill($0, for: provider) }
    }
}

extension MCPService {
    func runtimeServers(for provider: RuntimeProvider) async throws -> [RuntimeShareSource] {
        var items: [RuntimeShareSource] = []
        for record in try await globalRecords() {
            var authenticated = false
            if let account = record.oauthAccount {
                let identity = try await oauthAccount(name: record.name, resource: account.resource)
                authenticated = try await oauth.catalogIdentity(for: identity) != "anonymous"
            }
            items.append(.server(record, for: provider, authenticated: authenticated))
        }
        return items
    }
}

/// Save only the last acknowledged host ID and digest. Independent edits on
/// either side remain independent until the user explicitly updates the copy.
struct RuntimeSharePlan: Identifiable, Equatable {
    enum Action {
        case save(RuntimeSkillBundle?)
        case remove
        case rollback
    }
    struct Receipt: Codable {
        let id: UUID
        let revision: String
        let local: String
    }

    let source: RuntimeShareSource
    let provider: RuntimeProvider
    let machine: String
    let revision: String?
    let targetID: UUID?
    let problem: String?
    let current: Bool
    let shared: Bool
    let guardedEdits: Bool
    let needsFolder: Bool
    let supportsBundles: Bool
    let canRollBack: Bool

    var id: String { source.id }
    var receiptKey: String { Self.key(machine: machine, provider: provider, source: source) }
    private static func key(machine: String, provider: RuntimeProvider, source: RuntimeShareSource) -> String {
        let key = [machine, provider.rawValue, source.kind.rawValue, source.id].joined(separator: "\n")
        return "runtime.resource." + Data(key.utf8).runtimeDigest
    }

    init(source: RuntimeShareSource, machine: String, provider: RuntimeProvider, status: RuntimeStatus,
         installed: [RuntimeResource], defaults: WorkspaceDefaults) {
        self.source = source
        self.provider = provider
        self.machine = machine
        let shared = source.kind == .mcp && status.allows(.mcpProxy)
        self.shared = shared
        guardedEdits = status.allows(.resourceRevisions)
        let key = Self.key(machine: machine, provider: provider, source: source)
        let saved = defaults.data(for: key).flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
        let existing = installed.first {
            $0.kind == source.kind && (shared || $0.provider == provider) && $0.name.caseInsensitiveCompare(source.name) == .orderedSame
        }
        targetID = existing?.id
        revision = try? existing?.revision()
        needsFolder = source.needsFolder || existing?.skillBundle != nil
        supportsBundles = source.kind == .skill && status.allows(.skillBundles) && guardedEdits
        canRollBack = supportsBundles && existing?.previousSkillRevision != nil
        current = existing != nil && !needsFolder && saved?.local == source.revision
        if let issue = source.problem {
            problem = issue
        } else if !status.allows(.resources) || (!shared && !status.installed.contains(provider)) {
            problem = "Requires an installed client and Agents access."
        } else if let transport = source.transport, transport != .stdio, !status.allows(.marketplaceResources) {
            problem = "Update the runtime to use HTTPS servers."
        } else if needsFolder && !supportsBundles {
            problem = "Update the runtime to copy the complete skill folder."
        } else if existing != nil && (!guardedEdits || revision == nil || saved?.id != targetID || saved?.revision != revision) {
            problem = "A separate copy exists or changed on the runtime. Manage it in runtime settings."
        } else {
            problem = nil
        }
    }

    func command(_ action: Action) throws -> RuntimeCommand {
        guard problem == nil else { throw RuntimeFailure("This item is unavailable.") }
        switch action {
        case .remove:
            guard guardedEdits, let targetID, let revision else { throw RuntimeFailure("Reload the runtime.") }
            return .editResource(targetID, replacement: nil, revision: revision)
        case .rollback:
            guard canRollBack, let targetID, let revision else { throw RuntimeFailure("No previous skill is available.") }
            return .rollbackSkill(targetID, revision: revision)
        case .save(let bundle):
            guard (bundle == nil || supportsBundles), (!needsFolder || (bundle?.files.count ?? 0) > 1) else {
                throw RuntimeSkillFolder.invalid
            }
            try bundle?.validate(instructions: source.content)
            var item = RuntimeResource(id: targetID ?? UUID(), name: source.name, kind: source.kind,
                                       provider: provider, content: source.content, mcpTransport: source.transport)
            item.skillBundle = bundle
            if guardedEdits { return .editResource(item.id, replacement: item, revision: revision) }
            return .configure(item)
        }
    }
}
