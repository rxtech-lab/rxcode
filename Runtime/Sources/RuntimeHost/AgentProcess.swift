import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// Owned and driven exclusively by Runtime. A pipe reader on a dedicated queue
/// applies backpressure and never runs blocking I/O on the actor's executor.
final class AgentProcess {
    typealias Object = [String: Any]
    enum Output {
        case text(String)
        case tool(String)
        case session(String)
        case approve(String, Data, Data)
        case end(Bool)
    }
    var mcpServers: [Object] = []
    var authenticationMethod: String?
    let process = Process()
    /// Nil when the agent runs directly on the server.
    private(set) var container: Container?
    private let input = Pipe()
    private let output = Pipe()
    private let submission: RuntimeSubmission
    private let directory: URL
    private let instructions: String
    private let resume: String?
    private var session: String?
    private var receivedDelta = false
    private var group: Int32?

    init(
        executable: URL, directory: URL, submission: RuntimeSubmission, instructions: String,
        resume: String?
    ) {
        self.directory = directory
        self.submission = submission
        self.instructions = instructions
        self.resume = resume
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        switch submission.provider {
        case .codex: process.arguments = ["app-server", "--listen", "stdio://"]
        case .claude:
            var args = [
                "-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
                "--include-partial-messages", "--permission-prompt-tool", "stdio",
            ]
            if let resume { args += ["--resume", resume] }
            if let model = submission.model { args += ["--model", model] }
            if !instructions.isEmpty { args += ["--append-system-prompt", instructions] }
            process.arguments = args
        case .acp: break
        case .opencode: process.arguments = ["acp"]
        }
    }

    /// Call last, after the arguments and environment are complete.
    func enter(_ container: Container) {
        self.container = container
        container.wrap(process)
    }

    private func encode(_ object: Object) throws -> Data {
        try JSONSerialization.data(withJSONObject: object) + Data([10])
    }
    func send(_ bytes: Data) throws { try input.fileHandleForWriting.write(contentsOf: bytes) }
    private func rpc(_ id: Int, _ method: String, _ params: Object) throws {
        try send(encode(["jsonrpc": "2.0", "id": id, "method": method, "params": params]))
    }

    func start(runtime: Runtime, id: UUID) throws {
        try process.run()
        findGroup()
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if buffer.count > 4_194_304 { break }
                while let index = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<index])
                    buffer.removeSubrange(...index)
                    let done = DispatchSemaphore(value: 0)
                    Task {
                        await runtime.receive(line, for: id)
                        done.signal()
                    }
                    done.wait()
                }
            }
            Task { await runtime.exited(id) }
        }
        switch submission.provider {
        case .codex: try rpc(1, "initialize", ["clientInfo": ["name": "rxcode", "version": "1.0.0"]])
        case .opencode, .acp:
            try rpc(1, "initialize", ["protocolVersion": 1, "clientCapabilities": Object()])
        case .claude:
            try send(
                encode(["type": "user", "message": ["role": "user", "content": submission.prompt]]))
        }
    }

    /// The process can need a moment after it starts to lead its own group, so check again later.
    /// The group outlives it if it exits before the programs it started.
    private func findGroup() {
        let pid = process.processIdentifier
        if group == nil, getpgid(pid) == pid { group = pid }
    }

    func stop() {
        findGroup()
        try? input.fileHandleForWriting.close()
        if let group, group > 1, group != getpgrp() {
            kill(-group, SIGKILL)
        } else if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        container?.remove()
    }

    private func promptACP() throws {
        guard let session else { throw RuntimeFailure("Missing ACP session") }
        let text = instructions.isEmpty ? submission.prompt : instructions + "\n\n" + submission.prompt
        try rpc(
            4, "session/prompt", ["sessionId": session, "prompt": [["type": "text", "text": text]]])
    }

    func decode(_ line: Data) throws -> Output? {
        findGroup()
        // Clients can print log lines between messages.
        guard !line.isEmpty, let frame = try? JSONSerialization.jsonObject(with: line) as? Object else {
            return nil
        }
        let params = frame["params"] as? Object ?? [:]
        let method = frame["method"] as? String ?? ""
        let result = frame["result"] as? Object ?? [:]
        if frame["error"] != nil { return .end(false) }
        if submission.provider == .claude { return try claude(frame) }
        if let request = frame["id"], !method.isEmpty {
            func response(_ result: Object) throws -> Data {
                try encode(["jsonrpc": "2.0", "id": request, "result": result])
            }
            switch method {
            case "session/request_permission":
                let options = params["options"] as? [Object] ?? []
                let tool = params["toolCall"] as? Object ?? [:]
                let denied = try response(["outcome": ["outcome": "cancelled"]])
                guard
                    let once = options.first(where: { $0["kind"] as? String == "allow_once" })?["optionId"]
                        as? String,
                    (tool["kind"] as? String) != "question"
                else {
                    try send(denied)
                    return nil
                }
                return try .approve(
                    tool["title"] as? String ?? "Allow tool once?",
                    response(["outcome": ["outcome": "selected", "optionId": once]]), denied)
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
                let detail = params["command"] as? String ?? params["reason"] as? String ?? method
                return try .approve(
                    detail, response(["decision": "accept"]), response(["decision": "decline"]))
            default:
                try send(
                    encode([
                        "jsonrpc": "2.0", "id": request,
                        "error": ["code": -32601, "message": "Unsupported request"],
                    ]))
                return nil
            }
        }
        if let id = frame["id"] as? Int {
            if id == 1, case .acp = submission.provider {
                let capabilities = result["agentCapabilities"] as? Object
                let transports = capabilities?["mcpCapabilities"] as? Object
                for server in mcpServers {
                    guard let type = server["type"] as? String, transports?[type] as? Bool != true else { continue }
                    let name = server["name"] as? String ?? "this server"
                    throw RuntimeFailure(
                        "\(submission.provider.name) does not support \(type.uppercased()) MCP. Disable \(name) or choose a compatible client.")
                }
            }
            switch (submission.provider, id) {
            case (.codex, 1):
                try send(encode(["method": "initialized", "params": Object()]))
                // Docker blocks the namespaces that Codex's own sandbox needs, so the container
                // replaces it. Without that sandbox, "on-request" would never ask for approval.
                let contained = container != nil
                var thread: Object = [
                    "cwd": directory.path, "approvalPolicy": contained ? "untrusted" : "on-request",
                    "sandbox": contained ? "danger-full-access" : "workspace-write",
                    "developerInstructions": instructions,
                ]
                if let resume { thread["threadId"] = resume }
                try rpc(2, resume == nil ? "thread/start" : "thread/resume", thread)
            case (.codex, 2):
                guard let thread = (result["thread"] as? Object)?["id"] as? String else {
                    return .end(false)
                }
                var turn: Object = [
                    "threadId": thread, "input": [["type": "text", "text": submission.prompt]],
                ]
                if let model = submission.model { turn["model"] = model }
                try rpc(3, "turn/start", turn)
                return .session(thread)
            case (.acp, 1) where authenticationMethod != nil:
                try rpc(5, "authenticate", ["methodId": authenticationMethod ?? ""])
            case (.opencode, 1), (.acp, 1), (.acp, 5):
                var params: Object = ["cwd": directory.path, "mcpServers": mcpServers]
                if let resume { params["sessionId"] = resume }
                try rpc(2, resume == nil ? "session/new" : "session/load", params)
            case (.opencode, 2), (.acp, 2):
                guard let key = result["sessionId"] as? String ?? resume else { return .end(false) }
                session = key
                if let model = submission.model {
                    let selector = ACPModels(result)
                    // Antigravity's native list includes effort variants in availableModels.
                    // Only base IDs belong to its config option.
                    if let selector, let configID = selector.configID,
                        !submission.provider.isAntigravity || selector.options.contains(where: { $0.id == model })
                    {
                        try rpc(
                            3, "session/set_config_option",
                            ["sessionId": key, "configId": configID, "value": model])
                    } else {
                        try rpc(3, "session/set_model", ["sessionId": key, "modelId": model])
                    }
                } else {
                    try promptACP()
                }
                return .session(key)
            case (.opencode, 3), (.acp, 3): try promptACP()
            case (.opencode, 4), (.acp, 4): return .end(result["stopReason"] as? String == "end_turn")
            default: break
            }
        }
        switch method {
        case "item/agentMessage/delta":
            if let text = params["delta"] as? String { return .text(text) }
        case "turn/completed":
            return .end((params["turn"] as? Object)?["status"] as? String == "completed")
        case "item/started":
            if let type = (params["item"] as? Object)?["type"] as? String, type != "agentMessage" {
                return .tool(type)
            }
        case "session/update":
            guard session != nil, let update = params["update"] as? Object else { break }
            if update["sessionUpdate"] as? String == "agent_message_chunk",
                let text = (update["content"] as? Object)?["text"] as? String
            {
                return .text(text)
            }
            if let title = update["title"] as? String { return .tool(title) }
        default: break
        }
        return nil
    }

    private func claude(_ frame: Object) throws -> Output? {
        switch frame["type"] as? String {
        case "system":
            if let session = frame["session_id"] as? String { return .session(session) }
        case "stream_event":
            if let event = frame["event"] as? Object,
                let text = (event["delta"] as? Object)?["text"] as? String
            {
                receivedDelta = true
                return .text(text)
            }
        case "assistant":
            let blocks = (frame["message"] as? Object)?["content"] as? [Object] ?? []
            if let tool = blocks.first(where: { $0["type"] as? String == "tool_use" })?["name"] as? String {
                return .tool(tool)
            }
            if !receivedDelta { return .text(blocks.compactMap { $0["text"] as? String }.joined()) }
        case "control_request":
            guard let id = frame["request_id"], let request = frame["request"] as? Object else {
                return .end(false)
            }
            func reply(_ value: Object) throws -> Data {
                try encode([
                    "type": "control_response",
                    "response": ["subtype": "success", "request_id": id, "response": value],
                ])
            }
            let deny = try reply(["behavior": "deny", "message": "Declined"])
            guard request["subtype"] as? String == "can_use_tool",
                let name = request["tool_name"] as? String,
                name != "AskUserQuestion", let input = request["input"] as? Object
            else {
                try send(deny)
                return nil
            }
            let detail = input["command"] as? String ?? input["file_path"] as? String ?? ""
            return try .approve(
                name + " " + detail, reply(["behavior": "allow", "updatedInput": input]), deny)
        case "result": return .end(frame["is_error"] as? Bool == false)
        default: break
        }
        return nil
    }
}
