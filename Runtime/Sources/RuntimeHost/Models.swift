import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// The model selector an ACP session advertises: `configOptions` in current
/// clients, `models` in older ones.
struct ACPModels {
    /// Set when the model is chosen with `session/set_config_option`.
    let configID: String?
    let options: [RuntimeModel]

    init?(_ session: [String: Any]) {
        typealias Object = [String: Any]
        let legacy = (session["models"] as? Object)?["availableModels"] as? [Object]
        let selector = (session["configOptions"] as? [Object] ?? []).first {
            $0["category"] as? String == "model" && $0["type"] as? String == "select" && $0["id"] is String
        }
        let found: [Object]
        let key: String
        // An empty config selector must not hide a populated legacy list.
        if let selector, !(selector["options"] as? [Object] ?? []).isEmpty || (legacy ?? []).isEmpty {
            configID = selector["id"] as? String
            key = "value"
            // Options can be grouped, for example by provider.
            found = (selector["options"] as? [Object] ?? []).flatMap { option -> [Object] in
                guard let members = option["options"] as? [Object] else { return [option] }
                let name = [option["name"], option["group"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
                return members.map { $0.merging(["group": name as Any]) { _, group in group } }
            }
        } else if let models = legacy {
            configID = nil
            key = "modelId"
            found = models
        } else {
            return nil
        }
        var seen = Set<String>()
        options = Array(
            found.compactMap { option -> RuntimeModel? in
                // Skip names that a submission would refuse.
                guard let id = option[key] as? String, !id.isEmpty, !id.hasPrefix("-"), id.count <= 256,
                    seen.insert(id).inserted
                else { return nil }
                return RuntimeModel(
                    id: id, name: String((option["name"] as? String ?? id).prefix(256)),
                    group: (option["group"] as? String).map { String($0.prefix(256)) })
            }.prefix(1000))
    }
}

/// Opens a short ACP session to read the models a client offers.
struct ModelProbe: Sendable {
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    let directory: URL
    let authenticationMethod: String?
    var container: Container?
    var isAntigravity = false

    // The native list includes effort-specific IDs which the ACP config selector
    // collapses into one option per family. Older releases only support ACP.
    private func antigravityModels(limit: TimeInterval) -> [RuntimeModel] {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["models"]
        process.currentDirectoryURL = directory
        process.environment = environment
        var native = container
        native?.name += "-list"
        native?.wrap(process)
        defer { native?.remove() }
        guard let output = Container.run(process, limit: limit) else { return [] }
        var seen = Set<String>()
        return Array(output.split(whereSeparator: \.isNewline).compactMap { line -> RuntimeModel? in
            let columns = line.split(separator: "\t", maxSplits: 1)
            guard columns.count == 2 else { return nil }
            let id = String(columns[0])
            guard id.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,255}\z"#, options: .regularExpression) != nil,
                seen.insert(id).inserted else { return nil }
            return RuntimeModel(id: id, name: String(columns[1].prefix(256)))
        }.prefix(1000))
    }

    /// Nil if discovery failed. Blocks, so never call it on an actor.
    func run(limit: TimeInterval = 30) -> [RuntimeModel]? {
        let deadline = Date().addingTimeInterval(limit)
        if isAntigravity {
            let models = antigravityModels(limit: limit / 2)
            if !models.isEmpty { return models }
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        container?.wrap(process)
        guard (try? process.run()) != nil else { return nil }
        defer {
            container?.remove()
            try? input.fileHandleForWriting.close()
            let pid = process.processIdentifier
            if process.isRunning, pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
        }
        func send(_ frame: [String: Any]) throws {
            let frame = frame.merging(["jsonrpc": "2.0"]) { value, _ in value }
            try input.fileHandleForWriting.write(
                contentsOf: JSONSerialization.data(withJSONObject: frame) + Data([10]))
        }
        func open(_ id: Int) throws {
            try send([
                "id": id, "method": "session/new",
                "params": ["cwd": directory.path, "mcpServers": [Any]()] as [String: Any],
            ])
        }
        do {
            try send([
                "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientCapabilities": [String: Any]()] as [String: Any],
            ])
            let descriptor = output.fileHandleForReading.fileDescriptor
            var buffer = Data()
            while let chunk = Self.read(descriptor, until: deadline) {
                buffer.append(chunk)
                guard buffer.count <= 4_194_304 else { return nil }
                while let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<end])
                    buffer.removeSubrange(...end)
                    guard let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                        let id = frame["id"]
                    else { continue }
                    if frame["method"] != nil {
                        try send(["id": id, "error": ["code": -32601, "message": "Unsupported request"]])
                        continue
                    }
                    let error = frame["error"] as? [String: Any]
                    switch id as? Int {
                    case 1 where error == nil: try open(2)
                    case 2 where error?["code"] as? Int == -32000:
                        // Some clients need the chosen sign-in method in every new process.
                        guard let authenticationMethod else { return nil }
                        try send(["id": 3, "method": "authenticate", "params": ["methodId": authenticationMethod]])
                    case 3 where error == nil: try open(4)
                    case 2 where error == nil, 4 where error == nil:
                        return ACPModels(frame["result"] as? [String: Any] ?? [:])?.options ?? []
                    default: return nil
                    }
                }
            }
        } catch {}
        return nil
    }

    /// Nil at the deadline or at the end of the output.
    static func read(_ descriptor: Int32, until deadline: Date) -> Data? {
        var bytes = [UInt8](repeating: 0, count: 65536)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&request, 1, Int32(remaining * 1000) + 1)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return nil }
            #if canImport(Glibc)
                let count = Glibc.read(descriptor, &bytes, bytes.count)
            #else
                let count = Darwin.read(descriptor, &bytes, bytes.count)
            #endif
            if count < 0, errno == EINTR { continue }
            return count > 0 ? Data(bytes.prefix(count)) : nil
        }
    }
}

struct ModelCatalog {
    /// The client version and account these models belong to.
    let source: String
    var models: [RuntimeModel] = []
    var expires = Date.distantPast
    var probe: UUID?
}

extension Runtime {
    /// Returns what is known now. With `refresh`, missing or old lists load in the
    /// background and clients follow them through the runtime status.
    func modelCatalogs(_ clients: [RuntimeClient], refresh: Bool) -> [RuntimeModelCatalog] {
        clients.compactMap { client in
            switch client.id {
            case .codex, .claude: return nil
            case .opencode, .acp: break
            }
            let source = [client.active?.uuidString, client.version, client.path].map { $0 ?? "" }
                .joined(separator: "\n")
            if catalogs[client.id]?.source != source { catalogs[client.id] = ModelCatalog(source: source) }
            if refresh, !removing(client.id), let catalog = catalogs[client.id], catalog.probe == nil, catalog.expires < .now {
                loadModels(client)
            }
            let catalog = catalogs[client.id]
            return RuntimeModelCatalog(
                provider: client.id, models: catalog?.models ?? [], loading: catalog?.probe != nil)
        }
    }

    private func loadModels(_ client: RuntimeClient) {
        let provider = client.id
        let directory = root.appendingPathComponent("models", isDirectory: true)
        guard let environment = try? environment(provider, client.active),
            (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else { return }
        let executable = URL(fileURLWithPath: client.path)
        let isolated = isolation.enabled
        let program = program(executable)
        var probe = ModelProbe(
            executable: isolated ? URL(fileURLWithPath: program.path) : executable,
            arguments: provider == .opencode ? ["acp"] : arguments(provider), environment: environment,
            directory: directory,
            authenticationMethod: settings(provider).methods[client.active?.uuidString ?? "default"],
            isAntigravity: provider.isAntigravity)
        let id = UUID()
        catalogs[provider]?.probe = id
        Task {
            if isolated {
                // Jobs can change the client's settings, so it doesn't run outside a container here either.
                guard let engine = try? await engine(),
                    let container = try? container(
                        engine, id: id, provider: provider, account: client.active, directory: directory,
                        key: "models-" + provider.rawValue, programs: [program.mount])
                else {
                    guard catalogs[provider]?.probe == id else { return }
                    catalogs[provider]?.probe = nil
                    catalogs[provider]?.expires = .now.addingTimeInterval(60)
                    return
                }
                probe.container = container
            }
            // A dedicated thread, because a slow client would hold up the runtime on a small server.
            let models = await withCheckedContinuation { done in
                DispatchQueue.global(qos: .utility).async { [probe] in done.resume(returning: probe.run()) }
            }
            guard catalogs[provider]?.probe == id else { return }
            catalogs[provider]?.probe = nil
            catalogs[provider]?.expires = .now.addingTimeInterval(models?.isEmpty == false ? 600 : 60)
            if let models { catalogs[provider]?.models = models }
        }
    }
}
