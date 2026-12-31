import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

private typealias Object = [String: Any]

/// Keep the order clients advertise, omitting duplicates and IDs a submission would refuse.
private struct ModelOptions {
    private var seen = Set<String>()
    private(set) var models: [RuntimeModel] = []

    mutating func append(id: Any?, name: Any?, group: Any? = nil) {
        guard models.count < 1000, let id = id as? String, !id.isEmpty, !id.hasPrefix("-"),
            id.count <= 256, seen.insert(id).inserted else { return }
        let title = name as? String ?? ""
        models.append(RuntimeModel(
            id: id, name: title.isEmpty ? id : String(title.prefix(256)),
            group: (group as? String).map { String($0.prefix(256)) }))
    }
}

/// The model selector an ACP session advertises: `configOptions` in current
/// clients, `models` in older ones.
struct ACPModels {
    /// Set when the model is chosen with `session/set_config_option`.
    let configID: String?
    let options: [RuntimeModel]

    init?(_ session: [String: Any]) {
        let legacy = (session["models"] as? Object)?["availableModels"] as? [Object]
        let selector = (session["configOptions"] as? [Object] ?? []).first {
            ($0["category"] as? String ?? $0["id"] as? String) == "model"
                && $0["type"] as? String == "select" && $0["id"] is String
        }
        var list = ModelOptions()
        for option in selector?["options"] as? [Object] ?? [] {
            if let members = option["options"] as? [Object] {
                let name = [option["name"], option["group"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
                for item in members {
                    list.append(id: item["value"], name: item["name"], group: name)
                }
            } else {
                list.append(id: option["value"], name: option["name"], group: option["group"])
            }
        }
        // Empty groups must not hide a populated legacy list.
        if let selector, !list.models.isEmpty || (legacy ?? []).isEmpty {
            configID = selector["id"] as? String
        } else if let models = legacy {
            configID = nil
            for item in models {
                list.append(id: item["modelId"], name: item["name"], group: item["group"])
            }
        } else {
            return nil
        }
        options = list.models
    }
}

enum ModelProbeFailure: Error {
    case signInRequired
    case unavailable
}

typealias ModelProbeResult = Result<[RuntimeModel], ModelProbeFailure>

/// Reads a client's model catalog without sending a prompt.
struct ModelProbe: Sendable {
    let provider: RuntimeProvider
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    let directory: URL
    let authenticationMethod: String?
    var container: Container?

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

    /// Blocks, so never call it on an actor.
    func run(limit: TimeInterval = 30) -> ModelProbeResult {
        let deadline = Date().addingTimeInterval(limit)
        if provider.isAntigravity {
            let models = antigravityModels(limit: limit / 2)
            if !models.isEmpty { return .success(models) }
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        switch provider {
        case .codex: process.arguments = ["app-server", "--listen", "stdio://"]
        case .claude:
            process.arguments = [
                "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--no-session-persistence", "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
            ]
        case .opencode: process.arguments = ["acp"]
        case .acp: process.arguments = arguments
        }
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        container?.wrap(process)
        guard (try? process.run()) != nil else { return .failure(.unavailable) }
        defer {
            container?.remove()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            let pid = process.processIdentifier
            if process.isRunning, pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
            Runtime.release(process)
        }
        var connection = ModelConnection(
            input: input.fileHandleForWriting, output: output.fileHandleForReading, deadline: deadline)
        do {
            let models: [RuntimeModel]?
            switch provider {
            case .codex: models = try connection.codex()
            case .claude: models = try connection.claude()
            case .opencode, .acp: models = try connection.acp(directory: directory.path, method: authenticationMethod)
            }
            guard let models else { return .failure(.unavailable) }
            return .success(models)
        } catch let failure as ModelProbeFailure {
            return .failure(failure)
        } catch {
            return .failure(.unavailable)
        }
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

/// Sequential requests over newline-delimited JSON with a single deadline for all pages.
private struct ModelConnection {
    let input: FileHandle
    let output: FileHandle
    let deadline: Date
    var buffer = Data()

    private func send(_ frame: Object) throws {
        try input.write(contentsOf: JSONSerialization.data(withJSONObject: frame) + Data([10]))
    }

    private mutating func next() throws -> Object {
        while Date() < deadline {
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer.removeSubrange(...end)
                if let frame = try? JSONSerialization.jsonObject(with: line) as? Object { return frame }
                continue
            }
            guard let chunk = ModelProbe.read(output.fileDescriptor, until: deadline),
                buffer.count + chunk.count <= 4_194_304 else { break }
            buffer.append(chunk)
        }
        throw RuntimeFailure("The client did not return its models.")
    }

    private mutating func rpc(_ id: Int, _ method: String, _ params: Object) throws -> Object {
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        while true {
            let frame = try next()
            guard let key = frame["id"] else { continue }
            if frame["method"] != nil {
                try send(["jsonrpc": "2.0", "id": key, "error": ["code": -32601, "message": "Unsupported request"]])
            } else if key as? Int == id || key as? String == String(id) {
                return frame
            }
        }
    }

    // Never forward raw provider errors, which may include private account data.
    private func requiresSignIn(_ frame: Object, acp: Bool = false) -> Bool {
        guard let error = frame["error"] else { return false }
        let fields = error as? Object
        let code = fields?["code"] as? Int
        if code == 401 || (acp && code == -32000) { return true }
        guard let message = (fields?["message"] ?? error) as? String else { return false }
        let reason = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["not signed in", "not logged in", "authentication required", "please sign in", "please log in"]
            .contains { reason.hasPrefix($0) }
    }

    mutating func codex() throws -> [RuntimeModel]? {
        let start = try rpc(1, "initialize", ["clientInfo": ["name": "rxcode", "version": "1.0.0"]])
        if requiresSignIn(start) { throw ModelProbeFailure.signInRequired }
        guard start["error"] == nil else { return nil }
        try send(["jsonrpc": "2.0", "method": "initialized", "params": Object()])
        var list = ModelOptions()
        var cursors = Set<String>()
        var params = Object()
        for page in 0..<20 {
            let frame = try rpc(2 + page, "model/list", params)
            if requiresSignIn(frame) { throw ModelProbeFailure.signInRequired }
            guard let result = frame["result"] as? Object, let entries = result["data"] as? [Object] else { return nil }
            for entry in entries where entry["hidden"] as? Bool != true && entry["visibility"] as? String != "hidden" {
                list.append(id: entry["id"] ?? entry["model"], name: entry["displayName"])
            }
            guard let cursor = result["nextCursor"] as? String, !cursor.isEmpty, cursor.utf8.count <= 1024,
                cursors.insert(cursor).inserted, list.models.count < 1000 else { break }
            params["cursor"] = cursor
        }
        return list.models
    }

    mutating func claude() throws -> [RuntimeModel]? {
        let id = "rxcode-models"
        try send(["type": "control_request", "request_id": id, "request": ["subtype": "initialize"]])
        while true {
            let frame = try next()
            guard frame["type"] as? String == "control_response",
                let reply = frame["response"] as? Object, reply["request_id"] as? String == id else { continue }
            if requiresSignIn(reply) { throw ModelProbeFailure.signInRequired }
            guard let payload = reply["response"] as? Object, let entries = payload["models"] as? [Object] else { return nil }
            var list = ModelOptions()
            // The picker represents the default by omitting the model argument.
            for entry in entries where entry["value"] as? String != "default" {
                list.append(id: entry["value"], name: entry["displayName"])
            }
            return list.models
        }
    }

    mutating func acp(directory: String, method: String?) throws -> [RuntimeModel]? {
        let start = try rpc(1, "initialize", ["protocolVersion": 1, "clientCapabilities": Object()])
        if requiresSignIn(start, acp: true) { throw ModelProbeFailure.signInRequired }
        guard start["error"] == nil else { return nil }
        let params: Object = ["cwd": directory, "mcpServers": [Any]()]
        var session = try rpc(2, "session/new", params)
        if requiresSignIn(session, acp: true) {
            // Some clients need the chosen sign-in method in every new process.
            guard let method else { throw ModelProbeFailure.signInRequired }
            let auth = try rpc(3, "authenticate", ["methodId": method])
            if requiresSignIn(auth, acp: true) { throw ModelProbeFailure.signInRequired }
            guard auth["error"] == nil else { return nil }
            session = try rpc(4, "session/new", params)
            if requiresSignIn(session, acp: true) { throw ModelProbeFailure.signInRequired }
        }
        guard let result = session["result"] as? Object else { return nil }
        return ACPModels(result)?.options ?? []
    }
}

struct ModelCatalog {
    static let timeToLive: TimeInterval = 60 * 60
    /// The client version and account these models belong to.
    let source: String
    var models: [RuntimeModel] = []
    var requiresSignIn = false
    var expires = Date.distantPast
    var probe: UUID?

    func needsProbe(at now: Date) -> Bool {
        probe == nil && now >= expires
    }

    mutating func finish(_ result: ModelProbeResult, at now: Date = .now) {
        probe = nil
        requiresSignIn = result == .failure(.signInRequired)
        // Transient sign-in, container and empty responses must not erase a
        // working catalog or suppress retries for a full hour.
        guard case .success(let result) = result, !result.isEmpty else {
            expires = now.addingTimeInterval(60)
            return
        }
        models = result
        expires = now.addingTimeInterval(Self.timeToLive)
    }
}

extension Runtime {
    /// Returns what is known now. With `refresh`, missing or old lists load in the
    /// background and clients follow them through the runtime status.
    func modelCatalogs(_ clients: [RuntimeClient], refresh: Bool) -> [RuntimeModelCatalog] {
        let installed = Set(clients.map(\.id))
        catalogs = catalogs.filter { installed.contains($0.key) }
        return clients.map { client in
            let source = [client.active?.uuidString, client.version, client.path, String(client.configured)].map { $0 ?? "" }
                .joined(separator: "\n")
            if catalogs[client.id]?.source != source { catalogs[client.id] = ModelCatalog(source: source) }
            if refresh, !removing(client.id), catalogs[client.id]?.needsProbe(at: .now) == true {
                loadModels(client)
            }
            let catalog = catalogs[client.id]
            return RuntimeModelCatalog(
                provider: client.id, models: catalog?.models ?? [], loading: catalog?.probe != nil,
                requiresSignIn: catalog?.requiresSignIn)
        }
    }

    private func loadModels(_ client: RuntimeClient) {
        let provider = client.id
        // The working folder is writable in the container. Keep client configuration
        // left there by a probe separate from other clients and accounts.
        let account = client.active?.uuidString ?? "default"
        let directory = root.appendingPathComponent("model-probes/\(provider.rawValue)/\(account)", isDirectory: true)
        guard let environment = try? environment(provider, client.active),
            (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
        else {
            catalogs[provider]?.finish(.failure(.unavailable))
            return
        }
        let executable = URL(fileURLWithPath: client.path)
        let isolated = isolation.enabled
        let program = program(executable)
        var probe = ModelProbe(
            provider: provider,
            executable: isolated ? URL(fileURLWithPath: program.path) : executable,
            arguments: arguments(provider), environment: environment,
            directory: directory,
            authenticationMethod: settings(provider).methods[account])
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
                    catalogs[provider]?.finish(.failure(.unavailable))
                    return
                }
                probe.container = container
            }
            // A dedicated thread, because a slow client would hold up the runtime on a small server.
            let models = await withCheckedContinuation { done in
                DispatchQueue.global(qos: .utility).async { [probe] in done.resume(returning: probe.run()) }
            }
            guard catalogs[provider]?.probe == id else { return }
            catalogs[provider]?.finish(models)
        }
    }
}
