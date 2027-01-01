import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

extension Runtime {
    func configure(_ item: RuntimeResource, connection: RuntimeMCPCredentials? = nil, replacing: Bool = false) throws {
        var item = item
        guard item.name.range(of: #"\A[a-zA-Z0-9_-]{1,64}\z"#, options: .regularExpression) != nil,
            !item.content.isEmpty, item.content.utf8.count <= 64_000, !item.content.contains("\0"),
            !(state.resources ?? [:]).values.contains(where: {
                $0.id != item.id && (item.kind == .mcp || $0.provider == item.provider) && $0.kind == item.kind
                    && ($0.name.caseInsensitiveCompare(item.name) == .orderedSame || (item.marketplaceSlug != nil && $0.marketplaceSlug == item.marketplaceSlug))
            })
        else { throw RuntimeFailure("Invalid or duplicate resource name or content") }
        if let slug = item.marketplaceSlug {
            guard (1...512).contains(slug.utf8.count), slug.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw RuntimeFailure("Invalid marketplace identifier") }
        }
        if item.kind == .mcp { try item.prepareServer() }
        else if item.mcpTransport != nil { throw RuntimeFailure("Skills cannot specify an MCP transport.") }
        guard item.kind == .skill || item.skillBundle == nil else {
            throw RuntimeFailure("Only skills accept bundles.")
        }
        try item.skillBundle?.validate(instructions: item.content)
        var next = state
        let prior = state.resources?[item.id]
        item.mcpConnectionID = nil
        item.mcpRequiresSignIn = nil
        if replacing, let connection {
            let sealed = try identity.protect(connection, for: item)
            if next.mcpSecrets == nil { next.mcpSecrets = [:] }
            next.mcpSecrets?[item.id] = sealed
            item.mcpConnectionID = UUID()
            item.mcpRequiresSignIn = true
        } else if !replacing, prior?.kind == .mcp, item.kind == .mcp,
                  prior?.content == item.content, prior?.mcpTransport == item.mcpTransport,
                  prior?.marketplaceSlug == item.marketplaceSlug, prior?.name == item.name {
            item.mcpConnectionID = prior?.mcpConnectionID
            item.mcpRequiresSignIn = prior?.mcpRequiresSignIn
        } else {
            next.mcpSecrets?[item.id] = nil
            if item.kind == .mcp, prior?.mcpRequiresSignIn == true { item.mcpRequiresSignIn = true }
        }
        item.previousSkillRevision = nil
        if var previous = state.resources?[item.id], previous.kind == .skill, item.kind == .skill,
           previous.provider == item.provider, previous.name == item.name,
           previous.skillBundle != nil || item.skillBundle != nil {
            if previous.content == item.content && previous.skillBundle == item.skillBundle {
                item.previousSkillRevision = previous.previousSkillRevision
            } else {
                previous.previousSkillRevision = nil
                item.previousSkillRevision = try previous.revision()
                if next.previousSkills == nil { next.previousSkills = [:] }
                next.previousSkills?[item.id] = previous
            }
        } else {
            next.previousSkills?[item.id] = nil
        }
        var resources = next.resources ?? [:]
        resources[item.id] = item
        if item.skillBundle != nil, try JSONEncoder().encode(Array(resources.values)).count > 3_000_000 {
            throw RuntimeFailure("Remove unused resources before installing another bundle.")
        }
        next.resources = resources
        try commit(next)
    }

    func uninstall(_ provider: RuntimeProvider) throws -> RuntimeInstallation {
        guard !installing else { throw RuntimeFailure("Another installation is active") }
        guard !runs.values.contains(where: { $0.phase.active && client(for: $0).provider == provider }),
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
            "--no-audit", "--no-fund", "--registry=https://registry.npmjs.org",
        ]
        if !uninstalling { process.arguments?.append("--loglevel=info") }
        process.arguments?.append(uninstalling ? package : package + "@latest")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let monitor = uninstalling ? nil : InstallMonitor(process)
        do { try process.run() } catch { throw RuntimeFailure("Could not start npm on the runtime") }
        var started = RuntimeInstallation(provider: provider)
        started.uninstalling = uninstalling
        started.progress = monitor?.progress
        installation = started
        Task { await follow(process, for: started.id, limit: limit, monitor: monitor) }
        return started
    }

    private func follow(_ process: Process, for id: UUID, limit: TimeInterval, monitor: InstallMonitor?) async {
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
            guard installation?.id == id else { return }
            installation?.progress = monitor?.poll()
            success = Self.succeeded(process)
        }
        guard installation?.id == id else { return }
        installation?.progress = nil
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
            if let success = succeeded(process) {
                release(process)
                return success
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// On Linux, the run loop of the launching thread keeps a finished process, and its
    /// pipes, until `waitUntilExit` runs there. Commands that only use `succeeded` would
    /// add up until the runtime can't open another file. Call this on the launching thread.
    /// Gives up if a child still holds the process open, so also close its pipes.
    static func release(_ process: Process) {
        for _ in 0..<50 where process.isRunning { Thread.sleep(forTimeInterval: 0.001) }
        if !process.isRunning { process.waitUntilExit() }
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

private extension RuntimeResource {
    mutating func prepareServer() throws {
        let transport = mcpTransport ?? .stdio
        guard !["rxcode-ide", "rxcode-terminal", "rxcode_ide"].contains(name.lowercased()) else {
            throw RuntimeFailure("This server name is reserved for runtime tools.")
        }
        switch transport {
        case .http, .sse:
            guard let url = URL(string: content, encodingInvalidCharacters: false),
                url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
                url.user == nil, url.password == nil, url.fragment == nil,
                (1...65535).contains(url.port ?? 443)
            else { throw RuntimeFailure("Use an HTTPS server URL without credentials or a fragment.") }
        case .stdio:
            var lines = content.components(separatedBy: "\n")
            let command = lines[0]
            if !command.hasPrefix("/") {
                guard command.range(of: #"\A[a-zA-Z0-9_][a-zA-Z0-9_.+-]*\z"#, options: .regularExpression) != nil,
                    let executable = Workspace.executable(command)
                else { throw RuntimeFailure("The MCP command is unavailable on this runtime. Check its PATH or use an absolute path.") }
                lines[0] = executable.path
                content = lines.joined(separator: "\n")
            }
            // Directory search permissions alone can pass an executable check. Never bind
            // a directory as the executable of an isolated MCP process.
            let program = URL(fileURLWithPath: lines[0]).resolvingSymlinksInPath()
            guard content.utf8.count <= 64_000, FileManager.default.isExecutableFile(atPath: lines[0]),
                (try? program.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { throw RuntimeFailure("Specify an executable on this runtime, then one argument per line.") }
        }
    }
}

extension AgentProcess {
    func apply(_ bridges: [ToolBridge], provider: RuntimeProvider) throws {
        guard !bridges.isEmpty else { return }
        var config: [String: Any] = [:]
        var args = arguments
        for bridge in bridges {
            let server = bridge.resource(provider)
            let lines = server.content.components(separatedBy: "\n")
            let command = lines[0]
            let options = Array(lines.dropFirst())
            switch provider {
            case .codex:
                let encoder = JSONEncoder()
                encoder.outputFormatting = .withoutEscapingSlashes
                let prefix = "mcp_servers.\(server.name)"
                args += ["\(prefix).command=" + String(decoding: try encoder.encode(command), as: UTF8.self),
                         "\(prefix).args=" + String(decoding: try encoder.encode(options), as: UTF8.self)]
            case .claude:
                config[server.name] = ["command": command, "args": options] as Object
            case .acp:
                mcpServers.append(["name": server.name, "command": command, "args": options, "env": []])
            case .opencode:
                config[server.name] = ["type": "local", "command": lines] as Object
            }
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            provider == .claude ? "mcpServers" : "mcp": config
        ])
        let json = String(decoding: payload, as: UTF8.self)
        switch provider {
        case .claude: args += ["--mcp-config", json]
        case .opencode:
            environment["OPENCODE_CONFIG_CONTENT"] = json
        case .codex, .acp: break
        }
        arguments = args
    }
}
