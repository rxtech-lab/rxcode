import Foundation
import RuntimeProtocol

extension Runtime {
    func configure(_ item: RuntimeResource) throws {
        guard item.name.range(of: #"^[a-zA-Z0-9_-]{1,64}$"#, options: .regularExpression) != nil,
            !item.content.isEmpty, item.content.utf8.count <= 64_000,
            !(state.resources ?? [:]).values.contains(where: {
                $0.name == item.name && $0.provider == item.provider && $0.kind == item.kind
                    && $0.id != item.id
            })
        else { throw RuntimeFailure("Invalid or duplicate resource name or content") }
        if item.kind == .mcp {
            guard let command = item.content.components(separatedBy: "\n").first, command.hasPrefix("/"),
                FileManager.default.isExecutableFile(atPath: command), !item.content.contains("\0")
            else {
                throw RuntimeFailure(
                    "Specify an executable absolute path on this machine, then one argument per line")
            }
        }
        var next = state
        var resources = next.resources ?? [:]
        resources[item.id] = item
        next.resources = resources
        try commit(next)
    }

    func installProvider(_ provider: RuntimeProvider) async throws {
        guard let npm = Workspace.executable("npm") else {
            throw RuntimeFailure("Install Node.js with npm on the runtime first")
        }
        guard !installing else { throw RuntimeFailure("Another installation is active") }
        installing = true
        defer { installing = false }
        let package: String =
            switch provider {
            case .codex: "@openai/codex"
            case .claude: "@anthropic-ai/claude-code"
            case .opencode: "opencode-ai"
            }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let success = try await Task.detached {
            let process = Process()
            process.executableURL = npm
            process.currentDirectoryURL = home
            process.arguments = [
                "install", "--global", "--prefix", home.appendingPathComponent(".local").path,
                "--no-audit", "--no-fund", "--registry=https://registry.npmjs.org", package + "@latest",
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
        guard success else {
            throw RuntimeFailure("Provider installation failed. Check Node version and npm access.")
        }
    }
}

extension AgentProcess {
    func apply(_ resources: [RuntimeResource], provider: RuntimeProvider) throws {
        let servers = resources.filter { $0.kind == .mcp }
        guard !servers.isEmpty else { return }
        var config: [String: Any] = [:]
        var args = process.arguments ?? []
        for server in servers {
            let lines = server.content.components(separatedBy: "\n")
            switch provider {
            case .codex:
                let encoder = JSONEncoder()
                let command = String(decoding: try encoder.encode(lines[0]), as: UTF8.self)
                let arguments = String(
                    decoding: try encoder.encode(Array(lines.dropFirst())), as: UTF8.self)
                args += [
                    "-c", "mcp_servers.\(server.name).command=\(command)", "-c",
                    "mcp_servers.\(server.name).args=\(arguments)",
                ]
            case .claude:
                config[server.name] =
                    ["command": lines[0], "args": Array(lines.dropFirst())] as [String: Any]
            case .opencode: config[server.name] = ["type": "local", "command": lines] as [String: Any]
            }
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            provider == .claude ? "mcpServers" : "mcp": config
        ])
        let json = String(decoding: payload, as: UTF8.self)
        switch provider {
        case .claude: args += ["--mcp-config", json]
        case .opencode:
            var environment = ProcessInfo.processInfo.environment
            environment["OPENCODE_CONFIG_CONTENT"] = json
            process.environment = environment
        case .codex: break
        }
        process.arguments = args
    }
}
