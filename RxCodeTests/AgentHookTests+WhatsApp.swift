import Foundation
import RuntimeProtocol
import RxAgentCore
import RxCodeCore
import XCTest
@testable import RxCode

/// Turns written by other people on WhatsApp: what they may see, use and answer.
extension AgentHookTests {
    private func whatsAppAgent(_ provider: RxCodeCore.AgentProvider = .claudeCode) -> AgentProfile {
        let agent = AgentProfile(name: "Alex", agent: TaskAgentConfig(provider: provider, model: "opus"))
        state.agentProfiles.append(agent)
        state.agentMemoryNotes = [.init(agentId: agent.id, content: "Birthday in May")]
        return agent
    }

    private func message(group: Bool, tools: [UUID] = [], computer: ComputerAccess? = nil) -> WhatsAppHost.Message {
        .init(prompt: "When is the party?", chat: .init(group: group, tools: tools.map { $0.uuidString.lowercased() }, computer: computer))
    }

    private func script(_ steps: [MockAgentBackend.Step], for agent: AgentProfile) async {
        let session = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: session)] + steps + [.result(sessionId: session)],
                                    forCwd: state.agentWorkingDirectory(agent))
    }

    private func call(_ name: String, input: [String: RxCodeCore.JSONValue] = [:]) -> [MockAgentBackend.Step] {
        [.init(delay: 0.01, event: .assistant(.init(role: "assistant", content: [.toolUse(id: "call", name: name, input: input)]))),
         .init(delay: 0.01, event: .user(.init(toolUseId: "call", content: "secret", isError: false)))]
    }

    func testWhatsAppTurnsAreChatOnlyAndKeepMemoryOutOfGroups() async throws {
        let agent = whatsAppAgent()
        for group in [true, false] {
            await script([.assistantText("At six.")], for: agent)
            let stream = UUID()
            let text = try await state.whatsAppReply(message(group: group), agent: agent, stream: stream)
            XCTAssertEqual(text, "At six.")
            let sent = await backend.receivedRequests.last
            let request = try XCTUnwrap(sent)
            XCTAssertTrue(request.toolPolicy.chatOnly)
            XCTAssertTrue(request.isolatesClientMCP)
            XCTAssertNil(request.ideBridgeCommand, "No server is allowed, so there is nothing to connect.")
            XCTAssertNil(request.inProcessTools)
            let context = request.prompt + (request.extraSystemPrompt ?? "")
            XCTAssertTrue(context.contains("When is the party?"))
            XCTAssertTrue(context.contains("You are Alex"))
            XCTAssertEqual(context.contains("Birthday in May"), !group)
            XCTAssertNil(state.whatsAppTurns[stream])
        }
    }

    func testWhatsAppAnswerIsWithheldAfterAnyOtherTool() async throws {
        let agent = whatsAppAgent()
        await script(call("Bash", input: ["command": .string("cat notes")]) + [.assistantText("It says secret.")], for: agent)
        let withheld = try await state.whatsAppReply(message(group: false), agent: agent, stream: UUID())
        XCTAssertNil(withheld)

        await script([.init(delay: 0.01, event: .textDelta("Let me look."))] + call("mcp__rxcode-ide__mcp_search_tools")
            + [.init(delay: 0.01, event: .textDelta("It's at six."))], for: agent)
        let answer = try await state.whatsAppReply(message(group: false), agent: agent, stream: UUID())
        XCTAssertEqual(answer, "It's at six.")
    }

    func testWhatsAppRefusesClientsWithTheirOwnTools() async throws {
        let client = MockAgentBackend(provider: .acp)
        state.agentBackendOverrides[.acp] = client
        let answer = try await state.whatsAppReply(message(group: false), agent: whatsAppAgent(.acp), stream: UUID())
        XCTAssertNil(answer)
        let requests = await client.receivedRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func testWhatsAppTurnThatTakesTooLongStopsWithoutAnAnswer() async throws {
        let agent = whatsAppAgent()
        await script([.assistantText("Too late.", delay: 30)], for: agent)
        let stream = UUID()
        let answer = try await state.whatsAppReply(message(group: false), agent: agent, stream: stream, timeout: 1)
        XCTAssertNil(answer)
        XCTAssertFalse(state.sessionStates.values.contains { $0.activeStreamId == stream })
    }

    func testWhatsAppToolsStopAtTheAllowedServersAndTheEndOfTheTurn() async throws {
        let agent = whatsAppAgent()
        let stream = UUID()
        let tools = WhatsAppTurnTools(state: state, stream: stream)
        func refused(_ name: String) async -> Bool {
            do { _ = try await tools.ideHandleToolCall(name: name, arguments: .object([:]), sessionKey: "thread") } catch { return true }
            return false
        }
        state.whatsAppTurns[stream] = .init(agentID: agent.id, group: true, servers: [UUID()])
        let other = await refused("ide__get_threads")
        XCTAssertTrue(other)
        let search = await refused(MCPRouter.search)
        XCTAssertFalse(search)
        state.whatsAppTurns[stream] = .init(agentID: agent.id, group: true, servers: [])
        let empty = await refused(MCPRouter.search)
        XCTAssertTrue(empty)
        state.whatsAppTurns[stream] = nil
        let ended = await refused(MCPRouter.search)
        XCTAssertTrue(ended)
    }

    func testWhatsAppCommandsRunOnThisMacOnlyInTheOwnersChat() async throws {
        let agent = whatsAppAgent(), directory = FileManager.default.temporaryDirectory
        let secret = directory.appendingPathComponent("whatsapp-" + UUID().uuidString)
        try Data("private".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        let all = ComputerAccess(commands: true, files: true)
        for group in [false, true] {
            let stream = UUID(), allowed = all.tools(group: group)
            state.whatsAppTurns[stream] = .init(agentID: agent.id, group: group, servers: [], computer: allowed)
            state.whatsAppComputers[stream] = ChatComputer(tools: allowed) {
                if group { throw ChatComputer.Failure(ChatComputer.noContainer) }
                return .computer(in: directory)
            }
            let tools = WhatsAppTurnTools(state: state, stream: stream)
            let names = await tools.ideAvailableTools(forSession: "thread").map(\.name)
            XCTAssertEqual(names, group ? ["computer_run"] : ["computer_run", "computer_read_file", "computer_write_file", "computer_list_files"])
            for (name, field, value) in [("computer_run", "command", "cat '\(secret.path)'"), ("computer_read_file", "path", secret.path)] {
                let result = try? await tools.ideHandleToolCall(name: name, arguments: .object([field: .string(value)]), sessionKey: "thread")
                XCTAssertEqual(result?["content"]?[0]?["text"]?.stringValue, group ? nil : "private", name)
            }
            state.whatsAppTurns[stream] = nil
            state.whatsAppComputers.removeValue(forKey: stream)?.close()
            let ended = try? await tools.ideHandleToolCall(name: "computer_run", arguments: .object(["command": "true"]), sessionKey: "thread")
            XCTAssertNil(ended)
        }
    }

    func testWhatsAppOpensAContainerForGroupsOnly() async throws {
        actor Opened { var count = 0; func add() { count += 1 } }
        let opened = Opened(), agent = whatsAppAgent()
        state.openWhatsAppBox = {
            await opened.add()
            throw ChatComputer.Failure(ChatComputer.noContainer)
        }
        for (group, access, count) in [(false, ComputerAccess(commands: true, files: true), 0), (true, .init(commands: false, files: true), 0), (true, .none, 0), (true, .init(commands: true, files: false), 1)] {
            await script(call("mcp__rxcode-ide__computer_run") + [.init(delay: 0.05, event: .textDelta("Done."))], for: agent)
            let answer = try await state.whatsAppReply(message(group: group, computer: access), agent: agent, stream: UUID())
            XCTAssertEqual(answer, "Done.")
            let total = await opened.count
            XCTAssertEqual(total, count)
            let sent = await backend.receivedRequests.last
            XCTAssertEqual(sent?.toolPolicy.chatOnly, true, "The client's own shell stays off.")
            XCTAssertTrue(state.whatsAppComputers.isEmpty)
        }
    }

    func testWhatsAppApprovalsAskTheOwnerOnlyForServerTools() async {
        actor Owner: RxAgentCore.PermissionResolving {
            var asked: [String] = []
            let delay: Duration
            init(delay: Duration = .zero) { self.delay = delay }
            func resolve(_ request: RxAgentCore.PermissionRequest) async -> RxAgentCore.PermissionDecision {
                asked.append(request.toolName)
                try? await Task.sleep(for: delay)
                return .allow
            }
        }
        func request(_ name: String, _ input: [String: RxAgentCore.JSONValue] = [:]) -> RxAgentCore.PermissionRequest {
            .init(id: UUID().uuidString, toolName: name, toolInput: input, mode: .default)
        }
        func codex(_ tool: String) -> RxAgentCore.PermissionRequest {
            request("Edit", ["serverName": "rxcode-ide", "_meta": ["codex_approval_kind": "mcp_tool_call", "tool_name": .string(tool)]])
        }
        let owner = Owner()
        let claude = ChatOnlyPermissions(provider: .claudeCode, owner: owner)
        let other = ChatOnlyPermissions(provider: .codex, owner: owner)
        for refused in ["Bash", "Read", "mcp__rxcode-ide__ide__get_threads", "mcp__other__mcp_use_tool", MCPRouter.use] {
            let decision = await claude.resolve(request(refused))
            XCTAssertEqual(decision, .deny, refused)
        }
        for refused in [request("Edit"), request("Bash"), codex("ide__get_threads")] {
            let decision = await other.resolve(refused)
            XCTAssertEqual(decision, .deny)
        }
        for lookup in MCPRouter.lookups {
            let first = await claude.resolve(request("mcp__rxcode-ide__" + lookup))
            let second = await other.resolve(codex(lookup))
            XCTAssertEqual([first, second], [.allow, .allow])
        }
        // The permission itself was the approval, so it works while nobody is at the Mac.
        for tool in ComputerTool.names {
            let first = await claude.resolve(request("mcp__rxcode-ide__" + tool))
            let second = await other.resolve(codex(tool))
            XCTAssertEqual([first, second], [.allow, .allow])
        }
        let bare = await claude.resolve(request("computer_run"))
        XCTAssertEqual(bare, .deny)
        let before = await owner.asked
        XCTAssertTrue(before.isEmpty)
        let first = await claude.resolve(request("mcp__rxcode-ide__" + MCPRouter.use))
        let second = await other.resolve(codex(MCPRouter.use))
        XCTAssertEqual([first, second], [.allow, .allow])
        let after = await owner.asked
        XCTAssertEqual(after.count, 2)

        let away = ChatOnlyPermissions(provider: .claudeCode, owner: Owner(delay: .seconds(60)), patience: .milliseconds(50))
        let late = await away.resolve(request("mcp__rxcode-ide__" + MCPRouter.use))
        XCTAssertEqual(late, .deny)
    }
}
