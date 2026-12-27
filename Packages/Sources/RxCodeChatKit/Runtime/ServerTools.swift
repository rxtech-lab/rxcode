#if os(macOS)
    import Foundation
    import RuntimeProtocol

    /// Developer tools that agents need on a server. RxCode only checks for them.
    /// A local agent installs them, because every Linux system does it differently.
    public nonisolated enum ServerTool: String, CaseIterable, Identifiable, Sendable {
        case node, python, go, bun, docker

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .node: "Node.js"
            case .python: "Python"
            case .go: "Go"
            case .bun: "Bun"
            case .docker: "Docker"
            }
        }

        /// Succeeds only when the tool runs. Claude Code needs Node.js 18, and
        /// Debian ships Python without the parts that create environments.
        fileprivate var test: String {
            switch self {
            case .node: "try npm --version && try node -e 'process.exit(parseInt(process.versions.node) < 18 ? 1 : 0)'"
            case .python: "try python3 -c 'import ensurepip, venv'"
            case .go: "try go version"
            case .bun: "try bun --version"
            case .docker: "try docker --version"
            }
        }

        /// The only folders where the runtime service looks for programs.
        public static let path = "$HOME/.local/bin:$HOME/.opencode/bin:/usr/local/bin:/usr/bin:/bin"

        static let checkScript =
            """
            cd /
            PATH="\(path)"
            export PATH
            try() { timeout 10 "$@" </dev/null >/dev/null 2>&1; }

            """
            + allCases.map { "if \($0.test); then echo \($0.rawValue); fi" }.joined(separator: "\n")
            + "\necho checked"

        static func missing(in output: String) throws -> [ServerTool] {
            let lines = output.split(whereSeparator: \.isNewline).map(String.init)
            guard lines.last == "checked" else { throw RuntimeFailure("The server's tools couldn't be checked.") }
            return allCases.filter { !lines.contains($0.rawValue) }
        }
    }

    /// What an agent should install, and how to confirm it on the server itself.
    public struct ServerToolSetup {
        public let missing: [ServerTool]
        public let check: @MainActor () async throws -> [ServerTool]

        public init(missing: [ServerTool], check: @escaping @MainActor () async throws -> [ServerTool]) {
            self.missing = missing
            self.check = check
        }
    }

    extension SSHConnection {
        func missingTools() async throws -> [ServerTool] {
            try ServerTool.missing(in: await command(ServerTool.checkScript))
        }
    }
#endif
