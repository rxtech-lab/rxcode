import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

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

    func uninstall(_ provider: RuntimeProvider) throws -> RuntimeInstallation {
        guard !installing else { throw RuntimeFailure("Another installation is active") }
        guard !runs.values.contains(where: { $0.submission.provider == provider && $0.phase.active }),
            !logins.values.contains(where: { $0.provider == provider && !$0.prompt.finished })
        else { throw RuntimeFailure("Finish active jobs and sign-ins before uninstalling this agent.") }
        guard installedClients().contains(where: { $0.id == provider && $0.canUninstall == true })
        else { throw RuntimeFailure("This client must be removed on the server with its original installer.") }
        var config = settings(provider)
        if let release = config.release, let folder = releaseFolder(release) {
            // Retain accounts, credentials, profiles and conversation history for reinstall.
            config.release = nil
            try save(config, for: provider)
            do {
                try FileManager.default.removeItem(at: folder)
            } catch {
                config.release = release
                try save(config, for: provider)
                throw RuntimeFailure("Could not remove the installed client directory.")
            }
            catalogs[provider] = nil
            var job = RuntimeInstallation(provider: provider, finished: true)
            job.uninstalling = true
            installation = job
            return job
        }
        return try installProvider(provider, uninstalling: true)
    }

    func removing(_ provider: RuntimeProvider) -> Bool {
        installing && installation?.uninstalling == true && installation?.provider == provider
    }

    /// Returns once npm has started. A download can outlast any single request,
    /// so clients follow the result through the runtime status.
    func installProvider(_ provider: RuntimeProvider, uninstalling: Bool = false, limit: TimeInterval = 600) throws -> RuntimeInstallation {
        guard !installing else { throw RuntimeFailure("Another installation is active") }
        guard let npm = providerDirectory?.appendingPathComponent("npm") ?? Workspace.executable("npm") else {
            throw RuntimeFailure("Install Node.js with npm on the runtime first")
        }
        guard let package = provider.npmPackage else { throw RuntimeFailure("Select a registry release") }
        let home = providerDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        let process = Process()
        process.executableURL = npm
        process.currentDirectoryURL = home
        process.arguments = [
            uninstalling ? "uninstall" : "install", "--global", "--prefix", npmPrefix.path,
            "--no-audit", "--no-fund", "--registry=https://registry.npmjs.org", uninstalling ? package : package + "@latest",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw RuntimeFailure("Could not start npm on the runtime") }
        var started = RuntimeInstallation(provider: provider)
        started.uninstalling = uninstalling
        installation = started
        Task { await follow(process, for: started.id, limit: limit) }
        return started
    }

    private func follow(_ process: Process, for id: UUID, limit: TimeInterval) async {
        let pid = process.processIdentifier
        let deadline = Date().addingTimeInterval(limit)
        var success = Self.succeeded(process)
        while success == nil {
            // npm runs its own children, so stop the whole group.
            if Date() > deadline {
                let signal = Date() > deadline.addingTimeInterval(5) ? SIGKILL : SIGTERM
                kill(getpgid(pid) == pid ? -pid : pid, signal)
            }
            try? await Task.sleep(for: .milliseconds(250))
            success = Self.succeeded(process)
        }
        guard installation?.id == id else { return }
        installation?.finished = true
        if let provider = installation?.provider { catalogs[provider] = nil }
        if installation?.uninstalling == true {
            if success != true {
                installation?.error = "Could not uninstall the client. Check npm and file permissions on the server."
            }
        } else if success != true {
            installation?.error = "Provider installation failed. Check Node version and npm access."
        }
    }

    /// Blocks until the process itself ends, unlike `waitUntilExit` on Linux. See `succeeded`.
    static func wait(for process: Process) -> Bool {
        while true {
            if let success = succeeded(process) { return success }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// Nil while the process runs. On Linux, Foundation reports an exit only after
    /// the process's children, and any agent started at the same moment, have exited
    /// too. Read the process's own state first, without reaping it.
    static func succeeded(_ process: Process) -> Bool? {
        var info = siginfo_t()
        if waitid(P_PID, id_t(process.processIdentifier), &info, WEXITED | WNOHANG | WNOWAIT) == 0 {
            #if canImport(Glibc)
                let child = info._sifields._sigchld
                let (pid, status) = (child.si_pid, child.si_status)
            #else
                let (pid, status) = (info.si_pid, info.si_status)
            #endif
            return pid == 0 ? nil : info.si_code == CLD_EXITED && status == 0
        }
        guard !process.isRunning else { return nil }
        return process.terminationReason == .exit && process.terminationStatus == 0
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
            case .acp:
                mcpServers.append(["name": server.name, "command": lines[0], "args": Array(lines.dropFirst()), "env": []])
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
            var environment = process.environment ?? ProcessInfo.processInfo.environment
            environment["OPENCODE_CONFIG_CONTENT"] = json
            process.environment = environment
        case .codex, .acp: break
        }
        process.arguments = args
    }
}
