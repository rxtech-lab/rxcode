import Foundation
import os
import RxAgentClients
import RxCodeCore

/// Repeatable, crash-safe importer that migrates existing non-secret ACP client
/// configurations from RxCode's legacy `acp_clients.json` into `RxAgentClients.ACPClientStore`.
///
/// Security guarantees:
/// - Never reads, copies, rewrites, or deletes legacy credential stores or Keychain items.
/// - Strips unknown or credential-bearing environment variables, launch arguments, and inline URL credentials.
/// - Never replays legacy `authMethodId` as proof of authentication.
/// - Never writes secret values into imported profiles, migration state, diagnostics, or logs.
nonisolated struct LegacyAgentConfigImporter: Sendable {
    struct IncompleteClientNotice: Codable, Equatable, Sendable, Identifiable {
        var id: String { clientID }
        let clientID: String
        let displayName: String
        /// Names of omitted environment variables (never their values).
        let omittedEnvKeys: [String]
        /// Count of omitted credential-like launch arguments (never their values).
        let omittedArgCount: Int
        /// True when the executable or command itself was missing, unsafe, or contained credentials.
        let requiresExecutableReentry: Bool
    }

    struct MigrationState: Codable, Equatable, Sendable {
        var completed: Bool = false
        var processedLegacyIDs: [String] = []
        var importedProfileIDs: [String] = []
        var incompleteClients: [IncompleteClientNotice] = []
        var lastUpdatedAt: Date = Date()
    }

    struct ImportResult: Equatable, Sendable {
        let importedCount: Int
        let skippedExistingCount: Int
        let incompleteClients: [IncompleteClientNotice]
        let completed: Bool
    }

    private let store: ACPClientStore
    private let stateFile: URL
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "app.rxlab.flowcy.code",
        category: "LegacyAgentConfigImporter"
    )

    init(
        store: ACPClientStore = .init(),
        stateFile: URL? = nil
    ) {
        self.store = store
        self.stateFile = stateFile ?? store.file
            .deletingLastPathComponent()
            .appendingPathComponent("legacy-config-migration.json")
    }

    func loadState() -> MigrationState {
        guard let data = try? Data(contentsOf: stateFile),
              let state = try? JSONDecoder().decode(MigrationState.self, from: data)
        else { return MigrationState() }
        return state
    }

    /// Imports non-secret fields from legacy `ACPClientSpec` entries into `ACPClientStore`.
    /// Safe to run offline, signed out, repeatedly, or after interruption.
    @discardableResult
    func importLegacyClients(_ legacySpecs: [ACPClientSpec], force: Bool = false) throws -> ImportResult {
        var state = loadState()
        if state.completed && !force {
            return ImportResult(
                importedCount: 0,
                skippedExistingCount: legacySpecs.count,
                incompleteClients: state.incompleteClients,
                completed: true
            )
        }

        var currentProfiles = try store.load()
        var importedCount = 0
        var skippedExistingCount = 0

        for spec in legacySpecs {
            // Antigravity is managed directly via `AntigravityRuntime` / `AgentClientManager`.
            if Self.isAntigravityLegacySpec(spec) {
                if !state.processedLegacyIDs.contains(spec.id) {
                    state.processedLegacyIDs.append(spec.id)
                    try saveState(state)
                }
                continue
            }

            if !force && state.processedLegacyIDs.contains(spec.id) {
                skippedExistingCount += 1
                continue
            }

            // Match existing SDK profiles by stable ID, registry ID, or executable path.
            // Always preserve newer SDK configurations if already present.
            if Self.matchesExistingProfile(spec, in: currentProfiles) {
                skippedExistingCount += 1
                if !state.processedLegacyIDs.contains(spec.id) {
                    state.processedLegacyIDs.append(spec.id)
                }
                try saveState(state)
                continue
            }

            let sanitized = Self.sanitize(spec)
            let previous = currentProfiles
            currentProfiles.append(sanitized.profile)
            try store.save(currentProfiles, replacing: previous)
            importedCount += 1

            if !state.processedLegacyIDs.contains(spec.id) {
                state.processedLegacyIDs.append(spec.id)
            }
            if !state.importedProfileIDs.contains(sanitized.profile.id) {
                state.importedProfileIDs.append(sanitized.profile.id)
            }
            state.incompleteClients.removeAll { $0.clientID == sanitized.profile.id }
            if let notice = sanitized.incompleteNotice {
                state.incompleteClients.append(notice)
            }
            state.lastUpdatedAt = Date()
            // Save progress after every validated profile so crashes resume cleanly.
            try saveState(state)
            logger.info(
                "[Migration] imported non-secret ACP profile id=\(sanitized.profile.id, privacy: .public) enabled=\(sanitized.profile.enabled) incomplete=\(sanitized.incompleteNotice != nil)"
            )
        }

        state.completed = true
        state.lastUpdatedAt = Date()
        try saveState(state)
        return ImportResult(
            importedCount: importedCount,
            skippedExistingCount: skippedExistingCount,
            incompleteClients: state.incompleteClients,
            completed: true
        )
    }

    // MARK: - Strict Non-Secret Sanitization

    struct SanitizedResult: Sendable {
        let profile: ACPClientProfile
        let incompleteNotice: IncompleteClientNotice?
    }

    static func sanitize(_ spec: ACPClientSpec) -> SanitizedResult {
        var omittedEnvKeys = Set<String>()
        var omittedArgCount = 0
        var requiresExecutableReentry = false

        let rawLaunchEnv: [String: String]
        let sdkLaunch: ACPClient.Launch
        switch spec.launch {
        case .npx(let package, let args, let env):
            rawLaunchEnv = env
            let filteredArgs = filterArguments(args)
            omittedArgCount += filteredArgs.omittedCount
            if package.isEmpty || containsCredential(package) {
                requiresExecutableReentry = true
                sdkLaunch = .custom(command: "", args: [])
            } else {
                sdkLaunch = .npx(package: package, args: filteredArgs.safe)
            }

        case .uvx(let package, let args, let env):
            rawLaunchEnv = env
            let filteredArgs = filterArguments(args)
            omittedArgCount += filteredArgs.omittedCount
            if package.isEmpty || containsCredential(package) {
                requiresExecutableReentry = true
                sdkLaunch = .custom(command: "", args: [])
            } else {
                sdkLaunch = .uvx(package: package, args: filteredArgs.safe)
            }

        case .binary(let path, let args, let env):
            rawLaunchEnv = env
            let filteredArgs = filterArguments(args)
            omittedArgCount += filteredArgs.omittedCount
            if path.isEmpty || containsCredential(path) {
                requiresExecutableReentry = true
                sdkLaunch = .custom(command: "", args: [])
            } else {
                if !FileManager.default.isExecutableFile(atPath: path) {
                    requiresExecutableReentry = true
                }
                sdkLaunch = .binary(path: path, args: filteredArgs.safe)
            }

        case .custom(let command, let args, let env):
            rawLaunchEnv = env
            let filteredArgs = filterArguments(args)
            omittedArgCount += filteredArgs.omittedCount
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || containsCredential(trimmed) {
                requiresExecutableReentry = true
                sdkLaunch = .custom(command: "", args: [])
            } else {
                if trimmed.hasPrefix("/") && !FileManager.default.isExecutableFile(atPath: trimmed) {
                    requiresExecutableReentry = true
                }
                sdkLaunch = .custom(command: trimmed, args: filteredArgs.safe)
            }
        }

        let filteredExtraArgs = filterArguments(spec.extraArgs)
        omittedArgCount += filteredExtraArgs.omittedCount

        let safeBaseEnv = filterEnvironment(rawLaunchEnv, omittedKeys: &omittedEnvKeys)
        let safeExtraEnv = filterEnvironment(spec.extraEnv, omittedKeys: &omittedEnvKeys)

        let safeIcon = spec.iconURL.flatMap { containsCredential($0) ? nil : $0 }

        // Deliberately do NOT copy `spec.authMethodId` — the SDK discovers auth methods cleanly.
        let installation = ACPInstallation(
            id: spec.id,
            registryID: spec.registryId,
            version: spec.installedVersion,
            name: spec.displayName,
            launch: sdkLaunch,
            environment: safeBaseEnv,
            extraArguments: filteredExtraArgs.safe,
            extraEnvironment: safeExtraEnv,
            authMethodID: nil,
            icon: safeIcon
        )

        // An incomplete client must stay disabled until the user supplies its required fields.
        let effectiveEnabled = requiresExecutableReentry ? false : spec.enabled
        let profile = ACPClientProfile(installation: installation, enabled: effectiveEnabled)

        let sortedOmittedEnv = omittedEnvKeys.sorted()
        let notice: IncompleteClientNotice? =
            (!sortedOmittedEnv.isEmpty || omittedArgCount > 0 || requiresExecutableReentry)
            ? IncompleteClientNotice(
                clientID: profile.id,
                displayName: spec.displayName,
                omittedEnvKeys: sortedOmittedEnv,
                omittedArgCount: omittedArgCount,
                requiresExecutableReentry: requiresExecutableReentry
            )
            : nil

        return SanitizedResult(profile: profile, incompleteNotice: notice)
    }

    // MARK: - Explicit Safe Allowlists & Secret Detection

    private static let safeEnvAllowlist: Set<String> = [
        "LANG", "LC_ALL", "LC_CTYPE", "TZ", "TERM", "NO_COLOR", "CLICOLOR",
        "FORCE_COLOR", "DEBUG", "LOG_LEVEL", "RUST_LOG", "NODE_ENV",
        "ANTHROPIC_MODEL", "OPENAI_MODEL", "GEMINI_MODEL", "MODEL",
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS",
    ]

    private static let secretKeyFragments: [String] = [
        "KEY", "TOKEN", "SECRET", "PASS", "CRED", "AUTH", "COOKIE",
        "SESSION", "BEARER", "PRIVATE", "CERT", "OAUTH", "PAT", "JWT", "SIGN",
    ]

    private static let secretArgFlags: Set<String> = [
        "--api-key", "--apikey", "--token", "--access-token", "--auth-token",
        "--secret", "--client-secret", "--password", "--passwd", "--auth",
        "--bearer", "--credential", "--credentials", "--header", "-H", "-k",
    ]

    static func filterEnvironment(
        _ env: [String: String],
        omittedKeys: inout Set<String>
    ) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in env {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else { continue }
            if isSafeEnvironmentEntry(key: trimmedKey, value: value) {
                result[trimmedKey] = value
            } else {
                omittedKeys.insert(trimmedKey)
            }
        }
        return result
    }

    private static func isSafeEnvironmentEntry(key: String, value: String) -> Bool {
        let upper = key.uppercased()
        if secretKeyFragments.contains(where: { upper.contains($0) }) {
            return false
        }
        if containsCredential(value) {
            return false
        }
        // Only import keys explicitly known to be safe non-secret configuration.
        return safeEnvAllowlist.contains(key) || safeEnvAllowlist.contains(upper)
    }

    static func filterArguments(_ args: [String]) -> (safe: [String], omittedCount: Int) {
        var safe: [String] = []
        var omitted = 0
        var skipNext = false

        for arg in args {
            if skipNext {
                omitted += 1
                skipNext = false
                continue
            }
            let lower = arg.lowercased()
            if secretArgFlags.contains(lower) {
                omitted += 1
                skipNext = true
                continue
            }
            if let eqIndex = arg.firstIndex(of: "=") {
                let flag = String(arg[..<eqIndex]).lowercased()
                let rhs = String(arg[arg.index(after: eqIndex)...])
                if secretArgFlags.contains(flag)
                    || secretKeyFragments.contains(where: { flag.uppercased().contains($0) })
                    || containsCredential(rhs)
                {
                    omitted += 1
                    continue
                }
            }
            if containsCredential(arg) {
                omitted += 1
                continue
            }
            safe.append(arg)
        }
        return (safe, omitted)
    }

    /// Detects inline credentials, API keys, bearer headers, PEM blocks, and `scheme://user:pass@host` URLs.
    static func containsCredential(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let prefixes = [
            "sk-", "pk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
            "aiza", "xoxb-", "xoxp-", "xoxa-", "bearer ", "basic ", "-----begin ",
            "hf_", "ak_", "rk_",
        ]
        let lower = trimmed.lowercased()
        if prefixes.contains(where: { lower.contains($0) }) {
            return true
        }
        // Reject URLs containing embedded userinfo credentials (e.g. https://user:secret@host).
        if trimmed.range(of: #"[A-Za-z][A-Za-z0-9+.-]*://[^/\s@]+:[^/\s@]+@"#, options: .regularExpression) != nil {
            return true
        }
        // Reject key=value strings where the key looks secret.
        if let eq = trimmed.firstIndex(of: "=") {
            let lhs = String(trimmed[..<eq]).uppercased()
            if secretKeyFragments.contains(where: { lhs.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func matchesExistingProfile(_ spec: ACPClientSpec, in profiles: [ACPClientProfile]) -> Bool {
        profiles.contains { profile in
            if profile.id == spec.id { return true }
            if let registryID = spec.registryId, profile.installation.registryID == registryID {
                return true
            }
            if case .binary(let legacyPath, _, _) = spec.launch,
               case .binary(let sdkPath, _) = profile.installation.launch,
               !legacyPath.isEmpty,
               URL(fileURLWithPath: legacyPath).standardizedFileURL == URL(fileURLWithPath: sdkPath).standardizedFileURL
            {
                return true
            }
            return false
        }
    }

    private static func isAntigravityLegacySpec(_ spec: ACPClientSpec) -> Bool {
        let id = spec.id.lowercased()
        let registry = spec.registryId?.lowercased() ?? ""
        if ["antigravity", "antigravity-acp", "agy"].contains(id) || ["antigravity", "antigravity-acp"].contains(registry) {
            return true
        }
        switch spec.launch {
        case .binary(let path, _, _), .custom(let path, _, _):
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            return ["agy", "antigravity", "agy_acp_server", "agy_acp_server.par", "antigravity-acp"].contains(name)
        default:
            return false
        }
    }

    private func saveState(_ state: MigrationState) throws {
        try FileManager.default.createDirectory(
            at: stateFile.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try JSONEncoder().encode(state)
        try data.write(to: stateFile, options: .atomic)
    }
}
