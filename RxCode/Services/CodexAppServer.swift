import Foundation
import RxAgentClients
import struct RxAgentCore.AgentModelOption
import RxCodeCore
import os

actor CodexAppServer {
    enum CodexError: LocalizedError {
        case binaryNotFound
        case versionCheckFailed(String)
        case spawnFailed(String)
        case startupFailed(method: String, directory: String, detail: String)
        case rateLimitsFailed(String)
        case loginFailed(String)
        case logoutFailed(String)

        var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "Could not find the codex CLI binary."
            case .versionCheckFailed(let detail):
                return "Version check failed: \(detail)"
            case .spawnFailed(let detail):
                return "Failed to spawn codex app-server: \(detail)"
            case let .startupFailed(method, directory, detail):
                return "Codex \(method) failed in \(directory): \(detail)"
            case .rateLimitsFailed(let detail):
                return detail
            case .loginFailed(let detail):
                return "Codex sign-in failed: \(detail)"
            case .logoutFailed(let detail):
                return "Codex sign-out failed: \(detail)"
            }
        }
    }

    struct RunningProcess {
        let process: Process
        let stdin: FileHandle

        func close() {
            try? stdin.close()
            if process.isRunning { process.terminate() }
        }
    }

    struct CodexRateLimitWindow {
        let percent: Double
        let resetsAt: Date?
        let durationMinutes: Int?
    }

    let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.claudework",
        category: "CodexAppServer"
    )
    var running: [UUID: RunningProcess] = [:]
    var stderrBuffers: [UUID: String] = [:]
    private let executableURL: URL?

    init(executableURL: URL? = nil) {
        self.executableURL = executableURL
    }
    static var candidatePaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            AgentRuntimeInstaller.executablePath(for: .codex),
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.npm-global/bin/codex",
            "\(home)/.nvm/versions/node",
        ]
    }

    func findCodexBinary() async -> String? {
        if let executableURL { return executableURL.path }
        let fm = FileManager.default
        for path in Self.candidatePaths {
            if path.hasSuffix("/node") {
                if let found = findNvmCodexBinary(root: path) { return found }
                continue
            }
            let resolved = (path as NSString).resolvingSymlinksInPath
            if fm.fileExists(atPath: resolved) && fm.isExecutableFile(atPath: path) {
                logger.info("Found codex binary at \(path, privacy: .public)")
                return path
            }
        }

        do {
            let output = try await runShellCommand("/usr/bin/which", arguments: ["codex"])
            let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty, fm.isExecutableFile(atPath: path) {
                logger.info("Found codex binary on PATH at \(path, privacy: .public)")
                return path
            }
        } catch {
            logger.warning("PATH lookup failed while locating codex: \(error.localizedDescription)")
        }
        return nil
    }

    /// Summaries and artwork reviews receive their inputs directly and have no IDE bridge.
    func makeToolFreeClient() async throws -> CodexClient {
        guard let binary = await findCodexBinary() else { throw CodexError.binaryNotFound }
        return CodexClient(binaryPath: binary, sandbox: .readOnly,
                           mcpVerification: CodexMCPVerificationPolicy(requiredBridgeName: nil))
    }

    func checkVersion() async throws -> String {
        guard let binary = await findCodexBinary() else { throw CodexError.binaryNotFound }
        let output = try await runShellCommand(binary, arguments: ["--version"])
        let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else { throw CodexError.versionCheckFailed("Empty version output") }
        return version
    }

    func fetchModelOptions(binary: String?, accountDirectory: URL?, generation: Int) async -> [AgentModelOption] {
        // The SDK keys its own short-lived cache by executable, directory and
        // environment. A new login may reuse both the directory and executable.
        let client = CodexClient(binaryPath: binary, accountDirectory: accountDirectory,
                                 environment: ["RXCODE_ACCOUNT_GENERATION": String(generation)])
        let models = await client.availableModels()
        return models == client.fallbackModels ? [] : models
    }

    func finalize(streamId: UUID) {
        stderrBuffers.removeValue(forKey: streamId)
        running.removeValue(forKey: streamId)?.close()
    }
}

enum AppStateModelFormatter {
    nonisolated static func codexDisplayName(_ model: String) -> String {
        model
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { part in
                part.uppercased().hasPrefix("GPT") ? part.uppercased() : part.capitalized
            }
            .joined(separator: " ")
    }
}

extension CodexAppServer {
    static func fastModeDefaults(fromCatalog catalog: JSONValue) -> [String: Bool] {
        var result: [String: Bool] = [:]
        for model in catalog["models"]?.arrayValue ?? [] {
            guard let id = model["slug"]?.stringValue, !id.isEmpty,
                  model["visibility"]?.stringValue != "hidden" else { continue }
            let tiers = model["service_tiers"]?.arrayValue
            let supported = tiers?.contains { $0["id"]?.stringValue == "priority" }
                ?? (model["additional_speed_tiers"]?.arrayValue?.contains(.string("fast")) == true)
            if supported { result[id] = model["default_service_tier"]?.stringValue == "priority" }
        }
        return result
    }

    static func reasoningLevels(fromCatalog catalog: JSONValue) -> [(String, [ReasoningLevel])] {
        var entries: [(String, [ReasoningLevel])] = []
        for model in catalog.objectValue?["models"]?.arrayValue ?? [] {
            guard let fields = model.objectValue, fields["visibility"]?.stringValue != "hidden",
                  let modelID = fields["slug"]?.stringValue else { continue }
            var levels: [ReasoningLevel] = []
            var seen = Set<String>()
            for option in fields["supported_reasoning_levels"]?.arrayValue ?? [] {
                guard let value = option.objectValue, let id = value["effort"]?.stringValue,
                      !id.isEmpty, seen.insert(id).inserted else { continue }
                levels.append(ReasoningLevel(id: id, displayName: id.capitalized,
                                             levelDescription: value["description"]?.stringValue))
            }
            entries.append((modelID, levels))
        }
        return entries
    }

}
