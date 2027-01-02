import Foundation
import os
import RuntimeProtocol
import RxAuthSwift
import RxCodeCore

// MARK: - Agents: answering on WhatsApp

/// What one WhatsApp turn may see and use. The server decides both for the chat it answers.
struct WhatsAppTurn: Equatable {
    let agentID: UUID
    /// In a group others read the answer, so the agent's memory stays out.
    let group: Bool
    let servers: Set<UUID>
    /// Commands and files the owner turned on. Files are never part of a group.
    var computer: [ComputerTool] = []
    var hasTools: Bool { !servers.isEmpty || !computer.isEmpty }
}

/// A new, empty Apple container for one group turn.
enum WhatsAppBox {
    @MainActor private static var download: Task<Void, any Error>?

    static func open() async throws -> ChatComputer.Place {
        let image = RuntimeIsolation.defaultImage
        do {
            if (try? await AppleContainerRuntime().execute(["image", "inspect", image])) == nil { try await pull(image) }
        } catch {
            throw ChatComputer.Failure(ChatComputer.noContainer)
        }
        try Task.checkCancellation()
        return try await ChatComputer.Box.apple(AppleContainerRuntime.executable, image: image,
                                                name: "flowcy-chat-" + UUID().uuidString.lowercased()).open()
    }

    /// Goes on when a turn ends before it is done, so the next one finds the image.
    @MainActor private static func pull(_ image: String) async throws {
        let task = download ?? Task { _ = try await AppleContainerRuntime().execute(["image", "pull", "--progress", "none", image]) }
        download = task
        defer { download = nil }
        try await task.value
    }
}

/// What this Mac last told the server and heard from it.
struct WhatsAppSync {
    var account: String?
    var checked = Date.distantPast
    var agent: UUID?
    var reported: [WhatsAppHost.Tool]?
}

extension AppState {
    static let whatsAppThreadLabel = "WhatsApp event"

    func startWhatsApp() {
        Task { [weak self] in
            while !Task.isCancelled, self != nil {
                await self?.pollWhatsApp()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Registration

    private func whatsAppRegistration(_ account: String, _ agent: UUID) -> String {
        "whatsapp.host." + account + "." + agent.uuidString
    }

    private func whatsAppHost(_ account: String, _ agent: UUID) -> WhatsAppHost? {
        let name = whatsAppRegistration(account, agent)
        guard UserDefaults.standard.bool(forKey: name),
              let raw = KeychainHelper.read(service: "app.rxlab.flowcy.whatsapp", account: name),
              let key = String(data: raw, encoding: .utf8) else { return nil }
        return WhatsAppHost(agent: agent, key: key)
    }

    func registeredWhatsAppHost(_ sessionKey: String) -> WhatsAppHost? {
        guard isSignedIn, let account = rxUser?.id, agentToolRole(forSession: sessionKey) == .mainAgent,
              let agent = agentContext(forSession: sessionKey)?.agent,
              allSessionSummaries.first(where: { $0.id == resolveCurrentSessionId(sessionKey) })?.threadLabel != Self.whatsAppThreadLabel else { return nil }
        return whatsAppHost(account, agent.id)
    }

    func registerWhatsApp(agent: AgentProfile, account: String) async throws {
        let key = UUID().uuidString + UUID().uuidString
        let name = whatsAppRegistration(account, agent.id)
        try KeychainHelper.save(Data(key.utf8), service: "app.rxlab.flowcy.whatsapp", account: name)
        try await makeCloudAPI(accountID: account).registerWhatsAppHost(id: agent.id, name: agent.displayName, key: key)
        UserDefaults.standard.set(true, forKey: name)
        whatsAppSync = .init()
    }

    /// The servers this agent can use, by name. Addresses and credentials stay here.
    func whatsAppTools(_ agent: UUID) async -> [WhatsAppHost.Tool] {
        let scope = whatsAppScope(agent)
        return await mcp.agentRecords(agentID: scope.agentID, projectPath: scope.projectPath).compactMap { record in
            record.stableID.map { .init(id: $0.uuidString.lowercased(), name: record.name) }
        }
    }

    func whatsAppScope(_ agent: UUID, servers: Set<UUID>? = nil) -> MCPService.ToolScope {
        .init(agentID: "profile:\(agent.uuidString)", projectPath: agentVirtualProject(id: agent)?.path, servers: servers)
    }

    /// Learns whether one of this Mac's agents was chosen, and picks up the job by itself.
    private func syncWhatsApp(_ account: String) async {
        if whatsAppSync.account != account { whatsAppSync = .init(account: account) }
        whatsAppSync.checked = .now
        guard let state = try? await makeCloudAPI(accountID: account).whatsAppState(), rxUser?.id == account else { return }
        let chosen = state.agents.first { $0.id == state.receiver && $0.kind == "mac" }
        guard let chosen, let id = chosen.localId.flatMap(UUID.init(uuidString:)), let agent = agentProfile(id: id) else {
            whatsAppSync.agent = nil
            return
        }
        if chosen.registered == false {
            do { try await registerWhatsApp(agent: agent, account: account) } catch {
                logger.error("[WhatsApp] registration failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            whatsAppSync = .init(account: account, checked: .now)
        }
        // A second Mac without the key must not take over from the first one.
        guard let host = whatsAppHost(account, id) else { return }
        if whatsAppSync.agent != id { whatsAppSync.reported = nil }
        whatsAppSync.agent = id
        let tools = await whatsAppTools(id)
        guard tools != whatsAppSync.reported else { return }
        do {
            try await host.report(tools)
            whatsAppSync.reported = tools
        } catch {
            logger.error("[WhatsApp] could not report tools")
        }
    }

    // MARK: Turns

    private func pollWhatsApp() async {
        guard isSignedIn, let account = rxUser?.id else { return }
        if whatsAppSync.account != account || whatsAppSync.checked.timeIntervalSinceNow < -60 { await syncWhatsApp(account) }
        while !Task.isCancelled, rxUser?.id == account, whatsAppSync.account == account,
              let id = whatsAppSync.agent, let agent = agentProfile(id: id), let host = whatsAppHost(account, id) {
            guard let ticket = try? await host.pending() else { return }
            do {
                try await answerWhatsApp(ticket, host: host, agent: agent)
            } catch WhatsAppHost.Failure.stale {
                // Another agent took over, or the owner withdrew the message.
            } catch {
                logger.error("[WhatsApp] turn failed: \(error.localizedDescription, privacy: .public)")
                try? await host.finish(ticket, success: false)
            }
        }
    }

    private func answerWhatsApp(_ ticket: WhatsAppHost.Ticket, host: WhatsAppHost, agent: AgentProfile) async throws {
        let message = try await host.claim(ticket)
        try await host.processing(ticket)
        let text = try await whatsAppReply(message, agent: agent, stream: ticket.claim)
        guard message.chat != nil, let text else {
            try await host.finish(ticket, success: text != nil)
            return
        }
        // Repeating the call doesn't send twice, so a lost response is safe to retry.
        for delay in [2, 5] {
            do { return try await host.answer(ticket, text: text) } catch WhatsAppHost.Failure.stale { throw WhatsAppHost.Failure.stale } catch {
                try await Task.sleep(for: .seconds(delay))
            }
        }
        try await host.answer(ticket, text: text)
    }

    /// Runs one turn in its own thread. Returns `nil` when there is nothing safe to send.
    func whatsAppReply(_ message: WhatsAppHost.Message, agent: AgentProfile, stream: UUID, timeout: TimeInterval? = nil) async throws -> String? {
        try await ensureAgentWorkingDirectory(agent)
        let config = resolvedAgentConfig(agent)
        let group = message.chat?.group ?? true
        let tools = message.chat?.computerTools ?? []
        whatsAppTurns[stream] = .init(agentID: agent.id, group: group,
                                      servers: Set((message.chat?.tools ?? []).compactMap(UUID.init(uuidString:))), computer: tools)
        if !tools.isEmpty {
            let directory = URL(filePath: agentWorkingDirectory(agent)), box = openWhatsAppBox
            whatsAppComputers[stream] = ChatComputer(tools: tools) { group ? try await box() : .computer(in: directory) }
        }
        // The bridge refuses calls from here on, even if the client is still running.
        defer {
            whatsAppTurns[stream] = nil
            whatsAppComputers.removeValue(forKey: stream)?.close()
        }
        let result = try await sendCrossProject(
            projectId: agent.id, threadId: nil, prompt: message.prompt, displayText: Self.whatsAppThreadLabel, hidePrompt: true,
            messageID: stream, streamID: stream, agentProvider: config.provider, model: config.model, effort: config.effort,
            permissionMode: .default, waitForResponse: true, timeoutSeconds: timeout ?? (tools.isEmpty ? 180 : 600),
            threadLabel: Self.whatsAppThreadLabel, skipHooks: true, includeIDEMCP: false)
        let thread = resolveCurrentSessionId(result.threadId)
        guard result.done, result.error == nil else {
            if sessionStates[thread]?.isStreaming == true {
                let window = WindowState()
                window.selectedProject = agentVirtualProject(id: agent.id)
                window.currentSessionId = thread
                await cancelStreaming(in: window, fireStopHooks: false)
            }
            return nil
        }
        return Self.whatsAppAnswer(in: stateForSession(thread).messages)
    }

    /// The agent's last words, without what it said while working. `nil` if it did anything besides talking
    /// and using the allowed servers: then the answer may contain something it should never have read.
    static func whatsAppAnswer(in messages: [ChatMessage]) -> String? {
        let blocks = messages.filter { $0.role == .assistant && !$0.isError }.flatMap(\.blocks)
        let calls = blocks.compactMap(\.toolCall)
        guard !blocks.isEmpty, calls.allSatisfy({ ChatOnly.permits($0.actionNameIdentifier) }) else { return nil }
        let start = blocks.lastIndex(where: \.isToolCall).map { $0 + 1 } ?? 0
        return blocks[start...].compactMap(\.text).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func whatsAppContext(_ stream: UUID, sessionKey: String) -> String {
        guard let turn = whatsAppTurns[stream], let agent = agentProfile(id: turn.agentID) else { return "" }
        registerAgentSession(sessionKey, projectId: agent.id)
        return AgentPromptBuilder.chatOnlyContext(agent: agent, memory: turn.group ? [] : agentMemory(agent.id))
    }
}

/// The only tools of a WhatsApp turn: the servers its owner allowed for this chat, and commands or files if they are on.
@MainActor
final class WhatsAppTurnTools: IDEToolHandling {
    private weak var state: AppState?
    private let stream: UUID

    init(state: AppState, stream: UUID) {
        self.state = state
        self.stream = stream
    }

    func ideAvailableTools(forSession sessionKey: String) async -> [IDETool] { tools }

    private var tools: [IDETool] {
        guard let turn = state?.whatsAppTurns[stream] else { return [] }
        return (turn.servers.isEmpty ? [] : MCPRouter.tools) + turn.computer.map { tool in
            IDETool(name: tool.rawValue, description: tool.description(group: turn.group), visibility: .alwaysIDEOnly,
                    inputSchema: (try? JSONDecoder().decode(JSONValue.self, from: tool.schema)) ?? .object([:]))
        }
    }

    func ideHandleToolCall(name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        if ComputerTool.names.contains(name), let state, let computer = state.whatsAppComputers[stream] {
            return state.textResult(try await computer.call(name, (arguments.objectValue ?? [:]).compactMapValues(\.stringValue)))
        }
        guard ChatOnly.bridgeTools.contains(name), let input = arguments.objectValue, let state,
              let turn = state.whatsAppTurns[stream], !turn.servers.isEmpty else {
            throw IDEToolError.notSupported("This tool isn't available on WhatsApp.")
        }
        let scope = state.whatsAppScope(turn.agentID, servers: turn.servers)
        if MCPRouter.lookups.contains(name) {
            return state.jsonTextResult(try await state.mcp.lookupTools(name, input: input, scope: scope))
        }
        return try await state.mcp.callRoutedTool(name, arguments: input, in: scope) { [weak state, stream] in
            guard await state?.whatsAppTurns[stream] == turn else { throw IDEToolError.notSupported("This WhatsApp turn ended.") }
        }
    }

    var inProcess: BackendSendRequest.InProcessTools {
        .init(tools: tools) { [self] name, arguments in
            try await ideHandleToolCall(name: name, arguments: arguments, sessionKey: stream.uuidString)
        }
    }
}
