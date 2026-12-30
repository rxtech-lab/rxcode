import Foundation
import RuntimeProtocol
import RuntimeTerminals
import Synchronization

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// Serves some of the runtime's tools to one agent run over MCP. The agent's
/// client starts a small adapter, also inside a container, that connects to
/// this socket. The terminals and the memory themselves stay with the runtime.
final class ToolBridge: Sendable {
    struct Tool: Sendable {
        let name: String
        let description: String
        let schema: Data
        let readOnly: Bool
    }

    static let terminalName = "rxcode-terminal"
    static let terminalInstructions = """


        Terminal: \(TerminalTool.guidance) Your terminals close when your turn ends, so wait for the user with \
        terminal_read and wait_for_user before you finish.
        """

    typealias Call = @Sendable (String, Data) async throws -> String

    let name: String
    let tools: [Tool]
    let socket: URL
    private let adapter: URL
    private let listener: Int32
    private let call: Call
    private let stopped = Mutex(false)

    var mounts: [Container.Mount] { [.init(adapter.path), .init(socket.path)] }

    func resource(_ provider: RuntimeProvider) -> RuntimeResource {
        .init(
            name: name, kind: .mcp, provider: provider,
            content: [adapter.path, "terminal", socket.path].joined(separator: "\n"))
    }

    static func terminalSocket(_ run: UUID, under root: URL) -> URL {
        // Unix limits the whole path to about a hundred bytes.
        root.appendingPathComponent("mcp/" + run.uuidString.prefix(8).lowercased())
    }

    static func memorySocket(_ run: UUID, under root: URL) -> URL {
        root.appendingPathComponent("mcp/" + run.uuidString.prefix(8).lowercased() + "m")
    }

    static func clean(_ run: UUID, under root: URL) {
        unlink(terminalSocket(run, under: root).path)
        unlink(memorySocket(run, under: root).path)
    }

    init(name: String, socket: URL, adapter: URL, tools: [Tool], call: @escaping Call) throws {
        self.name = name
        self.tools = tools
        self.socket = socket
        self.adapter = adapter
        self.call = call
        try FileManager.default.createDirectory(
            at: socket.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        #if os(Linux)
            let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
        #else
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        #endif
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socket.path.utf8)
        guard fd >= 0, path.count < MemoryLayout.size(ofValue: address.sun_path) else {
            if fd >= 0 { close(fd) }
            throw RuntimeFailure("Agent tools are unavailable")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        unlink(socket.path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(socket.path, 0o600) == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw RuntimeFailure("Agent tools are unavailable")
        }
        listener = fd
        Thread.detachNewThread { [self] in accept() }
    }

    func stop() {
        stopped.withLock { $0 = true }
        unlink(socket.path)
    }

    private func isReady(_ fd: Int32) -> Bool? {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&event, 1, 250)
        return stopped.withLock({ $0 }) ? nil : ready > 0
    }

    private func accept() {
        defer { close(listener) }
        while let ready = isReady(listener) {
            guard ready else { continue }
            #if canImport(Glibc)
                let fd = Glibc.accept(listener, nil, nil)
            #else
                let fd = Darwin.accept(listener, nil, nil)
            #endif
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            Thread.detachNewThread { [self] in serve(Connection(fd)) }
        }
    }

    /// Closes the socket once neither the reader nor a pending reply uses it.
    private final class Connection: Sendable {
        let fd: Int32
        private let writing = Mutex(())
        init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }
        func reply(_ line: Data) {
            writing.withLock { _ in
                var rest = line[...]
                while !rest.isEmpty {
                    #if canImport(Glibc)
                        let count = rest.withUnsafeBytes { Glibc.send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                    #else
                        let count = rest.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                    #endif
                    if count > 0 { rest = rest.dropFirst(count) } else if errno != EINTR { return }
                }
            }
        }
    }

    private func serve(_ connection: Connection) {
        var buffer = Data()
        var bytes = [UInt8](repeating: 0, count: 65_536)
        var calls: [Task<Void, Never>] = []
        // The client stopped, so nobody waits for these results.
        defer { calls.forEach { $0.cancel() } }
        while let ready = isReady(connection.fd) {
            guard ready else { continue }
            let count = recv(connection.fd, &bytes, bytes.count, 0)
            guard count > 0 else { return }
            buffer.append(contentsOf: bytes.prefix(count))
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
                calls.append(Task { [self] in
                    if let reply = await respond(to: line) { connection.reply(reply + Data([10])) }
                })
            }
            guard buffer.count < 1_048_576 else { return }
        }
    }

    // MARK: MCP

    func respond(to line: Data) async -> Data? {
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
            let id = message["id"], let method = message["method"] as? String
        else { return nil }
        let parameters = message["params"] as? [String: Any] ?? [:]
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
        switch method {
        case "initialize":
            reply["result"] = [
                "protocolVersion": parameters["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": name, "version": "1"],
            ]
        case "ping": reply["result"] = [:] as [String: Any]
        case "tools/list":
            reply["result"] = [
                "tools": tools.map { tool in
                    [
                        "name": tool.name, "description": tool.description,
                        "inputSchema": (try? JSONSerialization.jsonObject(with: tool.schema)) ?? [:],
                        "annotations": ["readOnlyHint": tool.readOnly],
                    ]
                }
            ]
        case "tools/call":
            guard let tool = parameters["name"] as? String, tools.contains(where: { $0.name == tool }),
                let arguments = try? JSONSerialization.data(withJSONObject: parameters["arguments"] as? [String: Any] ?? [:])
            else {
                reply["error"] = ["code": -32602, "message": "Unknown tool"]
                break
            }
            var text: String
            var failed = false
            do { text = try await call(tool, arguments) } catch {
                failed = true
                text = (error as? RuntimeFailure)?.message ?? "This tool is unavailable."
            }
            reply["result"] = ["content": [["type": "text", "text": text]], "isError": failed]
        default: reply["error"] = ["code": -32601, "message": "Method not found"]
        }
        return try? JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
    }
}

extension Runtime {
    /// Personal chats have somebody to ask. Assignments and automations report to another agent or run unattended.
    func terminalBridge(for run: RuntimeRun, resources: [RuntimeResource]) -> ToolBridge? {
        guard let serviceAdapter, run.isPersonalAgentMessage,
            !resources.contains(where: { $0.kind == .mcp && $0.name == ToolBridge.terminalName })
        else { return nil }
        let id = run.id
        let conversation = (run.conversationID ?? id).uuidString
        // Clients that don't tell their limit usually stop a tool call after a minute.
        let wait: Double =
            switch run.submission.provider {
            case .codex, .claude: 600
            case .opencode, .acp: 50
            }
        let tools = TerminalTool.allCases.map {
            ToolBridge.Tool(name: $0.rawValue, description: $0.summary, schema: $0.schema, readOnly: $0 == .read)
        }
        let bridge = try? ToolBridge(
            name: ToolBridge.terminalName, socket: ToolBridge.terminalSocket(id, under: root), adapter: serviceAdapter, tools: tools
        ) { [self, terminals] name, arguments in
            guard let tool = TerminalTool(rawValue: name) else { throw RuntimeFailure("Unknown tool") }
            return try await terminals.call(
                tool, arguments: arguments,
                host: TerminalToolHost(
                    conversation: conversation,
                    launch: { command, directory in
                        try await self.terminalLaunch(id, command: command, directory: directory)
                    },
                    approve: { tool, detail in
                        await self.approveTerminal(id, tool, detail: detail)
                    }, askSeconds: wait))
        }
        terminalBridges[id] = bridge
        return bridge
    }

    func closeTerminals(of run: UUID) {
        guard let bridge = terminalBridges.removeValue(forKey: run) else { return }
        bridge.stop()
        let conversation = (runs[run]?.conversationID ?? run).uuidString
        Task { await terminals.close(conversation: conversation) }
    }

    /// Approves one use at a time. The agent's other requests can be waiting too.
    private func approveTerminal(_ id: UUID, _ tool: TerminalTool, detail: String) async -> Bool {
        guard let process = processes[id] else { return false }
        if process.permissionMode == .auto { return true }
        while runs[id]?.pending != nil {
            guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return false }
        }
        let action = tool == .open ? "Run in a terminal: " : "Type in the terminal: "
        return await requestApproval(id, detail: action + detail).isAllowed
    }

    /// The same place the agent's own commands run in, with a terminal around it.
    private func terminalLaunch(_ id: UUID, command: String?, directory: String?) throws -> TerminalLaunch {
        guard let process = processes[id], runs[id]?.phase.active == true else {
            throw RuntimeFailure("This turn has ended.")
        }
        let folder = directory.map { $0.hasPrefix("/") ? $0 : process.directory.appendingPathComponent($0).path }
            ?? process.directory.path
        // The command is an argument, so its quotes keep their meaning.
        let shell = #"s=$(command -v bash || echo sh); if [ -n "$1" ]; then exec "$s" -c "$1"; else exec "$s"; fi"#
        guard let container = process.container else {
            return TerminalLaunch(
                executable: "/bin/sh", arguments: ["-c", shell, "sh", command ?? ""],
                environment: process.environment, directory: folder)
        }
        guard let serviceAdapter else { throw RuntimeFailure("Terminals are unavailable") }
        let mark = "/tmp/.rxcode-terminal-" + UUID().uuidString
        let engine = container.engine
        let name = container.name
        let adapter = serviceAdapter.path
        return TerminalLaunch(
            executable: engine.docker.path,
            arguments: [
                "exec", "--interactive", "--tty", "--env", "TERM=xterm-256color", "--env", "COLORTERM=truecolor",
                "--workdir", folder, name, "sh", "-c", "echo $$ > \"$2\"; " + shell, "sh", command ?? "", mark,
            ],
            environment: ProcessInfo.processInfo.environment, directory: "/",
            // Ending the `docker` command leaves its program running in the container.
            stop: {
                DispatchQueue.global(qos: .utility).async {
                    _ = Container.run(
                        engine.docker,
                        [
                            "exec", name, "sh", "-c",
                            "p=$(cat \"$1\") && kill -HUP -- -$p $p; sleep 1; kill -KILL -- -$p; rm -f \"$1\"", "sh", mark,
                        ], limit: 10)
                }
            },
            exchange: { port, request in
                let response = await withCheckedContinuation { done in
                    DispatchQueue.global(qos: .userInitiated).async {
                        done.resume(
                            returning: Container.exchange(
                                engine.docker, ["exec", "--interactive", name, adapter, "exchange", String(port)],
                                input: request, limit: 25))
                    }
                }
                guard let response, !response.isEmpty else {
                    throw RuntimeFailure("Nothing is waiting for this sign-in anymore. Start the sign-in again.")
                }
                return response
            })
    }
}

extension Container {
    /// Raw output of a command that reads one small request. Blocks, so never call it on an actor.
    fileprivate static func exchange(_ docker: URL, _ arguments: [String], input: Data, limit: TimeInterval) -> Data? {
        let process = Process()
        let request = Pipe()
        let output = Pipe()
        process.executableURL = docker
        process.arguments = arguments
        process.standardInput = request
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        defer {
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            Runtime.release(process)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            try? request.fileHandleForWriting.write(contentsOf: input)
            try? request.fileHandleForWriting.close()
        }
        let deadline = Date().addingTimeInterval(limit)
        var data = Data()
        while data.count <= HTTPExchange.responseLimit,
            let part = ModelProbe.read(output.fileHandleForReading.fileDescriptor, until: deadline)
        {
            data.append(part)
        }
        return data.count <= HTTPExchange.responseLimit ? data : nil
    }
}
