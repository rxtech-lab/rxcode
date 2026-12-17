import Foundation
import RxAgentCore
import RxCodeCore

nonisolated struct FlowcyCloudBackend: Sendable {
    static let productionURL = URL(string: "https://www.flowcy.dev/api/v1")!
    // The SDK forwards HTTP client failures as localized strings. Keep these
    // distinct from HTTP status failures and malformed protocol events.
    enum StreamFailure: String, LocalizedError {
        case incomplete = "Flowcy could not complete this response."
        case interrupted = "Flowcy response was interrupted."

        var errorDescription: String? { rawValue }
    }

    let sdkBackend: SDKAgentBackend
    private let transport: FlowcyTransport

    init(auth: RxAuthService, permission: PermissionServer) {
        self.init(baseURL: Self.productionURL, permission: permission) { await auth.accessToken(forceRefresh: $0) }
    }

    init(baseURL: URL, session: URLSession = .shared, permission: PermissionServer,
         token: @escaping @Sendable (Bool) async -> String?) {
        let transport = FlowcyTransport(baseURL: baseURL, session: session, permission: permission, token: token)
        self.transport = transport
        sdkBackend = SDKAgentBackend(provider: .flowcy, capabilities: RxCodeCore.AgentProvider.flowcy.staticCapabilities,
                                  permissionServer: permission) { request in
            .init(transport.client(context: request))
        }
    }

    func fetchModels() async throws -> [AgentModel] { try await transport.fetchModels() }

    /// MCP and background completions never receive workspace authority.
    func reply(model: String?, prompt: String) async throws -> String {
        let request = AgentSendRequest(threadID: AgentThreadID(UUID()), prompt: prompt,
                                       workingDirectory: URL(filePath: "/"), model: model, allowedTools: [])
        var text = ""
        for await event in transport.client(context: nil).send(request) {
            switch event {
            case .textDelta(let delta): text += delta
            case .failed(let error): throw IDEToolError.handlerFailed(error.description)
            case .turnEnded: return text
            default: break
            }
        }
        throw CancellationError()
    }
}

/// Flowcy is stateless. Each request replays completed desktop tool calls and results.
private actor FlowcyTransport {
    private let token: @Sendable (Bool) async -> String?
    private let baseURL: URL
    private let session: URLSession
    private let permission: PermissionServer
    private enum RequestError: LocalizedError {
        case invalidChatRequest
        var errorDescription: String? { "Flowcy request failed (HTTP 400)." }
    }

    init(baseURL: URL, session: URLSession = .shared, permission: PermissionServer,
         token: @escaping @Sendable (Bool) async -> String?) {
        self.baseURL = baseURL
        self.session = session
        self.permission = permission
        self.token = token
    }

    private func request(_ path: String, body: Data? = nil) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        for refresh in [false, true] {
            try Task.checkCancellation()
            guard let token = await token(refresh) else {
                throw IDEToolError.handlerFailed("Sign in to Flowcy in Settings to use Cloud Chat.")
            }
            var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 90)
            request.httpMethod = body == nil ? "GET" : "POST"
            request.httpBody = body
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(body == nil ? "application/json" : "application/x-ndjson", forHTTPHeaderField: "Accept")
            if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw IDEToolError.handlerFailed("Invalid Flowcy response.") }
            switch http.statusCode {
            case 200..<300: return (bytes, http)
            case 400: throw RequestError.invalidChatRequest
            case 401 where !refresh: continue
            case 401: throw IDEToolError.handlerFailed("Flowcy sign-in expired. Sign in again in Settings.")
            case 429: throw IDEToolError.handlerFailed("Flowcy usage or request limit reached. Wait for the allowance to reset or select a less expensive model.")
            default: throw IDEToolError.handlerFailed("Flowcy request failed (HTTP \(http.statusCode)).")
            }
        }
        throw IDEToolError.handlerFailed("Flowcy sign-in expired.")
    }

    func fetchModels() async throws -> [AgentModel] {
        nonisolated struct Catalog: Decodable {
            struct Model: Decodable { let modelId: String; let alias: String }
            let models: [Model]
        }
        let (bytes, _) = try await request("agent/models")
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            guard data.count <= 4_000_000 else { throw IDEToolError.handlerFailed("Flowcy model catalog is too large.") }
        }
        return try JSONDecoder().decode(Catalog.self, from: data).models.map {
            AgentModel(provider: .flowcy, id: $0.modelId, displayName: $0.alias)
        }
    }

    private struct ModelStep {
        var text = ""
        var calls: [FlowcyToolCall] = []

        var assistantMessage: AppJSON {
            var content: [AppJSON] = []
            if !text.isEmpty { content.append(.object(["type": .string("text"), "text": .string(text)])) }
            return .object(["role": .string("assistant"), "content": .array(content + calls.map(\.callPart))])
        }
    }

    private func transcript(history: [ChatMessage], prompt: String) throws -> [AppJSON] {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw IDEToolError.invalidArguments("Enter a prompt to send to Flowcy.")
        }
        var messages: [AppJSON] = []
        for message in history where !message.isError && !message.isCompactBoundary {
            var step = ModelStep()
            var results: [AppJSON] = []
            func flush() {
                if !results.isEmpty {
                    messages.append(step.assistantMessage)
                    messages.append(.object(["role": .string("tool"), "content": .array(results)]))
                } else if !step.text.isEmpty {
                    messages.append(.object(["role": .string(message.role.rawValue), "content": .string(step.text)]))
                }
                step = ModelStep()
                results.removeAll()
            }
            for block in message.blocks {
                if let text = block.text, !text.isEmpty {
                    if !results.isEmpty { flush() }
                    if !step.text.isEmpty { step.text += "\n\n" }
                    step.text += text
                } else if message.role == .assistant, let saved = block.toolCall, let output = saved.result,
                          let call = FlowcyToolCall(saved: saved) {
                    step.calls.append(call)
                    results.append(call.resultPart(output, isError: saved.isError))
                }
            }
            flush()
        }
        messages.append(.object(["role": .string("user"), "content": .string(prompt)]))
        return messages
    }

    /// Keep the native API's limits local to each request. The saved chat and the
    /// set of executed call IDs still span the entire turn.
    private func chatBody(model: String?, messages: inout [AppJSON], tools: [AppJSON]) throws -> Data {
        let encoder = JSONEncoder()
        var fields: [String: AppJSON] = ["tools": .array(tools)]
        if let model, model != AgentModel.flowcyDefaultID { fields["modelId"] = .string(model) }
        while true {
            try Task.checkCancellation()
            if messages.count <= 100 {
                fields["messages"] = .array(messages)
                let body = try encoder.encode(fields)
                if body.count <= 1_000_000 { return body }
                fields["messages"] = nil
            }

            // Evict complete past turns first. After the current user prompt,
            // every model step is an assistant call batch and its matching results.
            if let nextPrompt = messages.indices.dropFirst().first(where: { messages[$0]["role"] == .string("user") }) {
                messages.removeFirst(nextPrompt)
            } else if messages.count > 3 {
                messages.removeSubrange(1...2)
            } else {
                throw IDEToolError.handlerFailed("The current prompt, tools and latest results exceed Flowcy’s request size limit.")
            }
        }
    }

    private func modelStep(model: String?, messages: inout [AppJSON], terminalEnabled: Bool, questionEnabled: Bool = false, presentationEnabled: Bool = false,
                           managedTools: [IDETool] = [], onText: @Sendable (String) -> Void) async throws -> ModelStep {
        var tools = terminalEnabled ? [FlowcyToolCall.terminalDefinition] : []
        if presentationEnabled { tools.append(FlowcyToolCall.presentationDefinition) }
        if questionEnabled { tools.append(FlowcyToolCall.questionDefinition) }
        tools += managedTools.map {
            .object(["name": .string($0.name), "description": .string(String($0.description.prefix(10_000))),
                     "inputSchema": $0.inputSchema])
        }
        let managedNames = Set(managedTools.map(\.name))
        let body = try chatBody(model: model, messages: &messages, tools: tools)
        let (bytes, response) = try await request("agent/chat", body: body)
        guard response.mimeType == "application/x-ndjson" else { throw IDEToolError.handlerFailed("Invalid Flowcy stream.") }
        var step = ModelStep()
        var byteCount = 0
        func countPayload(_ size: Int) throws {
            byteCount += size
            guard byteCount <= 1_000_000 else { throw IDEToolError.handlerFailed("Flowcy response is too large.") }
        }
        var finished = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard !line.isEmpty else { continue }
            guard !finished, line.utf8.count <= 1_000_000 else { throw IDEToolError.handlerFailed("Invalid Flowcy stream.") }
            let event = try JSONDecoder().decode(AppJSON.self, from: Data(line.utf8))
            switch event["type"]?.stringValue {
            case "text":
                guard let text = event["text"]?.stringValue else { throw IDEToolError.handlerFailed("Invalid Flowcy text event.") }
                try countPayload(text.utf8.count)
                step.text += text
                onText(text)
            case "tool-call":
                guard let call = FlowcyToolCall(event: event, terminalEnabled: terminalEnabled, questionEnabled: questionEnabled, presentationEnabled: presentationEnabled, managedNames: managedNames) else {
                    throw IDEToolError.handlerFailed("Flowcy requested an unavailable or invalid tool.")
                }
                try countPayload(line.utf8.count)
                step.calls.append(call)
            case "finish": finished = true
            case "error": throw FlowcyCloudBackend.StreamFailure.incomplete
            default: throw IDEToolError.handlerFailed("Invalid Flowcy stream.")
            }
        }
        try Task.checkCancellation()
        guard finished else { throw FlowcyCloudBackend.StreamFailure.interrupted }
        return step
    }

    private func run(_ turn: AgentSendRequest, context request: BackendSendRequest, permissionSessionID: String, terminalEnabled: Bool,
                     into continuation: AsyncStream<AgentEvent>.Continuation) async throws {
        var messages = try transcript(history: request.history, prompt: turn.prompt)
        var seen = Set<String>()
        var round = 1
        var questionEnabled = request.askUser != nil
        let availableMCPTools = request.isEphemeral || request.planMode ? [] : (request.inProcessTools?.tools ?? []).filter {
            (MCPRouter.handles($0.name) || $0.name == GroupTurnTools.name
                || (request.toolPolicy.role == .mainAgent && $0.name == IDEToolRegistry.agentSendEmailTool.name))
                && $0.inputSchema["type"]?.stringValue == "object"
        }
        let slots = 32 - (terminalEnabled ? 1 : 0) - (questionEnabled ? 1 : 0)
        let offersMCPSearch = availableMCPTools.count > slots
        let toolLimit = slots - (offersMCPSearch ? 1 : 0)
        var matchingTools = Array(availableMCPTools.prefix(toolLimit))
        while true {
            let managedTools = matchingTools + (offersMCPSearch ? [FlowcyToolCall.searchMCPTools] : [])
            let step: ModelStep
            do {
                step = try await modelStep(model: turn.model, messages: &messages, terminalEnabled: terminalEnabled,
                                           questionEnabled: questionEnabled, presentationEnabled: Self.offersPlanPresentation(request),
                                           managedTools: managedTools) { continuation.yield(.textDelta($0)) }
            } catch RequestError.invalidChatRequest where questionEnabled && round == 1 {
                // Older deployments reject new tool declarations before starting inference.
                questionEnabled = false
                continue
            }
            continuation.yield(.messageEnded(id: nil, usage: nil))
            if step.calls.isEmpty { return }
            guard step.calls.allSatisfy({ seen.insert($0.id).inserted }) else {
                throw IDEToolError.handlerFailed("Flowcy returned a duplicate tool call.")
            }
            // Validate the complete model step before acting. A broken stream, including
            // a missing finish after a tool call, must never start a local command.
            var results: [AppJSON] = []
            for call in step.calls {
                try Task.checkCancellation()
                let id = call.localID(streamID: turn.turnID)
                continuation.yield(.toolCallStarted(id: id, name: call.displayName))
                continuation.yield(.toolCallInput(id: id, input: call.input.mapValues(SDKJSON.init)))
                let result: UserMessage
                if let query = call.mcpSearchQuery {
                    let matches = FlowcyToolCall.matchingMCPTools(availableMCPTools, query: query)
                    matchingTools = Array(matches.prefix(toolLimit))
                    let output: AppJSON = .object([
                        "matched": .number(Double(matches.count)),
                        "available_next": .array(matchingTools.map { .object([
                            "name": .string($0.name), "description": .string($0.description)
                        ]) })
                    ])
                    result = UserMessage(toolUseId: id,
                                         content: output.prettyJSONString, isError: false)
                } else {
                    result = try await call.execute(request: request, sessionID: permissionSessionID, permission: permission)
                }
                continuation.yield(.toolCallResult(id: id, content: result.content, isError: result.isError))
                results.append(call.resultPart(result.content, isError: result.isError))
            }
            messages.append(step.assistantMessage)
            messages.append(.object(["role": .string("tool"), "content": .array(results)]))
            round += 1
        }
    }

    private static func offersPlanPresentation(_ request: BackendSendRequest) -> Bool {
        request.isEphemeral && request.inProcessTools?.tools.contains { tool in
            DebateTools.presentations.contains { $0.name == tool.name }
        } == true
    }

    nonisolated func client(context: BackendSendRequest?) -> HTTPAgentClient {
        HTTPAgentClient(id: "flowcy", displayName: "Flowcy Cloud",
                        capabilities: [.modelSelection, .askUserQuestion, .planMode, .mcpServers]) { [self] turn, output in
            try await execute(turn, context: context, into: output)
        }
    }

    private func execute(_ turn: AgentSendRequest, context: BackendSendRequest?,
                         into output: AsyncStream<AgentEvent>.Continuation) async throws {
        guard let request = context else {
            var messages = try transcript(history: [], prompt: turn.prompt)
            _ = try await modelStep(model: turn.model, messages: &messages, terminalEnabled: false) {
                output.yield(.textDelta($0))
            }
            return
        }
        let isNewThread = request.clientSessionKey.hasPrefix("pending-")
        let sessionId = turn.resumeSessionID ?? UUID().uuidString
        let permissionSessionID = isNewThread ? sessionId : request.clientSessionKey
        let terminalEnabled = !request.isEphemeral && request.cwd.hasPrefix("/") && !turn.planMode && turn.permissionMode != .plan
        if terminalEnabled && sessionId != permissionSessionID {
            // A thread switched from another provider keeps its original UI and permission key.
            await permission.registerSession(sid: permissionSessionID, projectKey: request.cwd, mode: request.permissionMode)
        }
        var tools = terminalEnabled ? ["Bash"] : []
        if Self.offersPlanPresentation(request) { tools.append(JSONUITool.flowcyName) }
        if request.askUser != nil { tools.append(IDEToolRegistry.askUser.name) }
        output.yield(.sessionStarted(.init(nativeSessionID: sessionId, model: turn.model, advertisedTools: tools)))
        try await run(turn, context: request, permissionSessionID: permissionSessionID,
                      terminalEnabled: terminalEnabled, into: output)
    }
}
