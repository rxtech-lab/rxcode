import Foundation
import RxCodeCore
import os

actor ClaudeCodeServer {
    let cliStore: CLISessionStore
    let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.claudework",
        category: "ClaudeCodeServer"
    )

    /// Cached PATH used for spawned subprocesses. Built once on first use.
    ///
    /// macOS GUI apps inherit a minimal PATH (`/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin`)
    /// that excludes Homebrew, nvm, and npm-global locations. Without overriding
    /// PATH for spawned processes, the `claude` CLI fails with
    /// `env: node: No such file or directory` when its `node` shebang resolver
    /// cannot locate Node.
    var cachedShellPath: String?
    /// Login-shell PATH `cachedShellPath` was merged from, so the merge is
    /// rebuilt when the resolver comes back with a different one.
    var cachedShellPathSource: String?

    init(cliStore: CLISessionStore) {
        self.cliStore = cliStore
    }

    // MARK: - Errors

    enum ClaudeError: LocalizedError {
        case binaryNotFound
        case versionCheckFailed(String)
        case processNotRunning
        case stdinUnavailable
        case spawnFailed(String)
        case interactiveLoginRequired

        var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "Could not find the claude CLI binary."
            case .versionCheckFailed(let detail):
                return "Version check failed: \(detail)"
            case .processNotRunning:
                return "No claude process is currently running."
            case .stdinUnavailable:
                return "stdin pipe is not available."
            case .spawnFailed(let detail):
                return "Failed to spawn claude process: \(detail)"
            case .interactiveLoginRequired:
                return "Claude Code needs an interactive terminal to complete sign-in."
            }
        }
    }
}

typealias ClaudeService = ClaudeCodeServer
