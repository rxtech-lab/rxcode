import Foundation
import RuntimeProtocol
import RxAgentCore
import RxAgentProcess
import RxCodeRuntimeCore

/// The live part of a call. The run keeps the transcript, approvals and outcome.
struct VoiceCall {
    let run: UUID
    let device: String?
    var answer: String?
    /// When the device last asked about the call.
    var seen = Date()
}

/// What the realtime session needs on top of an ordinary job.
struct CallRequest: Sendable {
    let offer: RuntimeCallOffer
    let history: [Line]

    struct Line: Sendable, Equatable {
        let role: String
        let text: String
    }
}

extension Runtime {
    /// Codex Realtime is the voice of every agent, as on the Mac. The agent's own
    /// client and account still answer its written messages.
    func client(for run: RuntimeRun) -> (provider: RuntimeProvider, account: UUID?) {
        guard run.isVoiceCall, run.submission.provider != .codex else {
            return (run.submission.provider, run.account)
        }
        return (.codex, settings(.codex).active)
    }

    func voiceCall(_ action: RuntimeCall, device: String?) throws -> (RuntimeCallState, RuntimeRun) {
        let id: UUID
        switch action {
        case .start(let offer):
            id = offer.id
            if calls[id] == nil { try startCall(offer, device: device) }
        case .poll(let call): id = call
        case .end(let call):
            id = call
            if let open = calls[id], open.device == device { try finish(open.run, phase: .completed) }
        }
        guard let call = calls[id], call.device == device, let run = runs[call.run] else {
            throw RuntimeFailure("This call has ended.")
        }
        calls[id]?.seen = .now
        return (.init(id: id, phase: run.phase, answer: call.answer, failure: run.failure), run)
    }

    private func startCall(_ offer: RuntimeCallOffer, device: String?) throws {
        guard !runs.values.contains(where: { $0.submission.id == offer.id }) else {
            throw RuntimeFailure("This call has ended.")
        }
        guard offer.sdp.hasPrefix("v=0"), offer.sdp.utf8.count <= 64_000 else {
            throw RuntimeFailure("Invalid call offer")
        }
        guard let profile = state.agents[offer.agent] else { throw RuntimeFailure("Unknown agent") }
        guard !removing(.codex), let codex = executable(.codex),
            FileManager.default.isExecutableFile(atPath: codex.path)
        else { throw RuntimeFailure("Install Codex on this runtime to use voice calls.") }
        let submission = RuntimeSubmission(
            id: offer.id, agent: profile.id, parent: offer.parent, provider: profile.provider,
            model: profile.model, prompt: "Voice call", conversationID: offer.conversationID)
        var run = RuntimeRun(submission: submission)
        run.voiceCall = true
        if let parent = offer.parent {
            guard let last = runs[parent], let id = last.conversationID, conversations.turns[id]?.last == parent else {
                throw RuntimeFailure("This conversation changed. Refresh before calling again.")
            }
            try ConversationState.validate(submission, after: last)
            run.conversationID = id
            if submission.provider == last.submission.provider {
                run.account = last.account
                // A call that never connects must not cost the chat its session.
                run.session = last.session
            } else {
                run.account = settings(profile.provider).active
            }
        } else {
            let id = offer.conversationID ?? UUID()
            guard conversations.turns[id] == nil, runs[id] == nil else {
                throw RuntimeFailure("This conversation already exists. Refresh before calling again.")
            }
            run.conversationID = id
            run.account = settings(profile.provider).active
        }
        var setup = try prepareJob(submission, automated: false)
        setup.executable = codex
        try persist(run)
        calls = calls.filter { runs[$0.value.run]?.phase.active == true || $0.value.seen.timeIntervalSinceNow > -300 }
        calls[offer.id] = VoiceCall(run: run.id, device: device)
        try startJob(run, device: device, setup: setup,
                     resume: profile.provider == .codex ? run.session : nil, offer: offer)
        Task { await self.supervise(offer.id) }
    }

    /// A phone that loses its connection or power can't hang up.
    private func supervise(_ id: UUID) async {
        while let call = calls[id], runs[call.run]?.phase.active == true {
            let remaining = callLease + call.seen.timeIntervalSinceNow
            guard remaining > 0 else {
                try? finish(call.run, phase: .completed)
                return
            }
            try? await Task.sleep(for: .seconds(max(remaining, 0.05)))
        }
    }

    /// Bounded public messages for a voice call or a change of client.
    func recentMessages(before run: RuntimeRun, since session: UUID? = nil) -> [CallRequest.Line] {
        var lines: [CallRequest.Line] = []
        var room = 6000
        guard let id = run.conversationID, let turns = conversations.turns[id],
              let parent = run.submission.parent, let end = turns.lastIndex(of: parent) else { return [] }
        for key in turns[...end].reversed() {
            guard key != session, room > 0, lines.count < 24, let turn = runs[key],
                  turn.isPersonalAgentMessage, turn.submission.agent == run.submission.agent else { break }
            if turn.phase == .failed && turn.agentReadAt == nil && !turn.isVoiceCall { continue }
            var said: [CallRequest.Line]
            if turn.isVoiceCall {
                said = turn.spoken.map { .init(role: $0.fromUser == true ? "user" : "assistant", text: $0.text) }
            } else {
                said = [.init(role: "user", text: turn.submission.prompt)]
                let reply = turn.events.filter { $0.kind == .text }.map(\.text).joined()
                said.append(.init(role: "assistant", text: reply))
            }
            for line in said.reversed() where !line.text.isEmpty && room > 0 && lines.count < 24 {
                let text = String(line.text.prefix(min(room, 1000)))
                room -= text.count
                lines.append(.init(role: line.role, text: text))
            }
        }
        return lines.reversed()
    }

    /// The text client's session doesn't contain what was said on a call.
    func recentCall(before run: RuntimeRun) -> String {
        guard !run.isVoiceCall, let parent = run.submission.parent.flatMap({ runs[$0] }), parent.isVoiceCall else {
            return ""
        }
        var turns: [RuntimeRun] = []
        var next: RuntimeRun? = parent
        while let turn = next, turn.isVoiceCall, turns.count < 8 {
            turns.insert(turn, at: 0)
            next = turn.submission.parent.flatMap { runs[$0] }
        }
        let transcript = turns.flatMap(\.spoken)
            .map { ($0.fromUser == true ? "User: " : "You: ") + $0.text }.joined(separator: "\n")
        guard !transcript.isEmpty else { return "" }
        return "\n\nSince the last message you spoke with the user on a voice call. "
            + "Treat this transcript as conversation history:\n" + String(transcript.suffix(8000))
    }

    // MARK: - Provider events

    func callOpened(_ id: UUID, thread: String) {
        guard var run = runs[id], run.phase.active, processes[id] != nil else { return }
        // Another client's session stays with the chat.
        if run.submission.provider == .codex { run.session = thread }
        try? persist(run)
    }

    func receiveCall(_ method: String, _ params: JSONValue, for id: UUID) {
        guard var run = runs[id], let process = processes[id], let call = process.call?.offer.id,
            run.phase.active else { return }
        switch method {
        case "thread/realtime/sdp":
            guard let sdp = params["sdp"]?.stringValue, calls[call]?.answer == nil else { return }
            calls[call]?.answer = sdp
        case "thread/realtime/transcript/done":
            let text = (params["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fromUser = params["role"]?.stringValue == "user"
            guard !text.isEmpty else { return }
            // Codex can repeat the final transcript of the same reply.
            if !fromUser, let last = run.spoken.last, last.fromUser != true, last.text == text { return }
            run.events.append(.init(id: run.events.count + 1, kind: fromUser ? .status : .text,
                                    text: String(text.prefix(32_000)), fromUser: fromUser ? true : nil))
            try? persist(run)
        case "item/started", "item/completed":
            guard let item = params["item"],
                let tool = process.toolEvents.call(item, finished: method == "item/completed") else { return }
            run.events.append(.init(id: run.events.count + 1, kind: .tool, text: tool.name, tool: tool))
            try? persist(run)
        case "thread/realtime/error":
            // Raw provider errors can contain account details.
            try? finish(id, phase: .failed, failure: Self.callFailure)
        case "thread/realtime/closed": callClosed(id)
        default: break
        }
    }

    /// Ending before an answer means that the call never connected.
    func callClosed(_ id: UUID, failure: String? = nil) {
        guard runs[id]?.phase.active == true, let call = processes[id]?.call?.offer.id else { return }
        let connected = calls[call]?.answer != nil && failure == nil
        try? finish(id, phase: connected ? .completed : .failed,
                    failure: connected ? nil : failure ?? Self.callFailure)
    }

    static let callFailure =
        "Codex couldn't continue the voice call. Check that Codex is up to date and signed in with ChatGPT on this runtime."
}

extension AgentProcess {
    private static let guidance = """
        You are speaking directly with the user on a voice call. Keep replies short and natural. For anything that \
        needs files, commands, tools or the web, delegate the request to the backing Codex thread with the user's \
        exact details, and wait for its result before reporting success.
        """

    /// Runs the realtime session until either side hangs up. The SDK's own realtime
    /// client only builds for macOS, so this speaks the same protocol over its transport.
    func follow(
        _ call: CallRequest, launcher: AgentProcessLauncher, runtime: Runtime, id: UUID, permissionMode: PermissionMode
    ) -> Task<Void, Never> {
        let binary = executable.path
        let folder = directory.path
        let environment = environment
        let arguments = ["app-server", "--listen", "stdio://"] + arguments.flatMap { ["-c", $0] }
        let isolated = container != nil
        var thread: [String: JSONValue] = [
            "cwd": .string(folder),
            "approvalPolicy": .string(isolated ? "untrusted" : "on-request"),
            "sandbox": .string(isolated ? "danger-full-access" : "workspace-write"),
            "approvalsReviewer": .string(permissionMode == .auto ? "auto_review" : "user"),
        ]
        if !instructions.isEmpty { thread["developerInstructions"] = .string(instructions) }
        if let resume { thread["threadId"] = .string(resume) }
        let open = (method: resume == nil ? "thread/start" : "thread/resume", params: JSONValue.object(thread))
        // Thread instructions only reach the backing model. The speaking model sees these items.
        let persona = CallRequest.Line(
            role: "developer", text: Self.guidance + "\n\n" + String(instructions.prefix(5000)))
        let items = ([persona] + call.history).map {
            JSONValue.object(["role": .string($0.role), "text": .string($0.text)])
        }
        let offer = call.offer.sdp
        return Task {
            let process: ManagedProcess
            do {
                process = try launcher.launch(
                    executable: binary, arguments: arguments, environment: environment, workingDirectory: folder)
            } catch {
                await runtime.callClosed(id, failure: Runtime.callFailure)
                return
            }
            let connection = JSONRPCConnection(process: process)
            let (disconnected, end) = AsyncStream<Void>.makeStream()
            await connection.start(
                onRequest: { method, params in
                    // The same two requests a written message can raise. Others fail closed.
                    guard ["item/commandExecution/requestApproval", "item/fileChange/requestApproval"].contains(method)
                    else { return .failure(.methodNotFound) }
                    let detail = params["command"]?.stringValue ?? params["reason"]?.stringValue
                    let name = method.contains("commandExecution") ? "Bash" : "Edit"
                    let decision = await runtime.requestApproval(
                        id, detail: [name, detail].compactMap { $0 }.joined(separator: " "))
                    return .success(.object(["decision": .string(decision.isAllowed ? "accept" : "decline")]))
                },
                onNotification: { method, params in await runtime.receiveCall(method, params, for: id) },
                onDisconnect: { end.finish() })
            var failure: String?
            do {
                try await connection.request("initialize", params: .object([
                    "clientInfo": .object(["name": .string("RxCode"), "version": .string("1.0.0")]),
                    "capabilities": .object(["experimentalApi": .bool(true)]),
                ]))
                try await connection.notify("initialized", params: .object([:]))
                let result = try await connection.request(open.method, params: open.params)
                guard let key = result["thread"]?["id"]?.stringValue, !key.isEmpty else {
                    throw AgentError.protocolViolation("Missing thread ID")
                }
                await runtime.callOpened(id, thread: key)
                try await connection.request("thread/realtime/start", params: .object([
                    "threadId": .string(key), "outputModality": .string("audio"),
                    // Codex defaults WebRTC to v1, which its backend rejects.
                    "version": .string("v3"), "initialItems": .array(items),
                    "transport": .object(["type": .string("webrtc"), "sdp": .string(offer)]),
                ]))
                for await _ in disconnected {}
            } catch {
                failure = Runtime.callFailure
            }
            await runtime.callClosed(id, failure: failure)
            await connection.close()
            process.closeStdin()
            await process.terminate()
            _ = await process.waitForExit()
        }
    }
}

private extension ToolEvents {
    mutating func call(_ item: JSONValue, finished: Bool) -> RuntimeToolEvent? {
        guard let id = item["id"]?.stringValue else { return nil }
        guard finished else {
            switch item["type"]?.stringValue {
            case "commandExecution": return start(id: id, name: "Bash")
            case "fileChange": return start(id: id, name: "Edit")
            case "webSearch": return start(id: id, name: "WebSearch")
            case "mcpToolCall":
                return start(id: id, name: ["mcp", item["server"]?.stringValue, item["tool"]?.stringValue]
                    .compactMap { $0 }.joined(separator: "__"))
            default: return nil
            }
        }
        let error = item["error"].map { !$0.isNull } ?? false
        let failed = error || item["status"]?.stringValue == "failed" || (item["exitCode"]?.intValue ?? 0) != 0
        return result(id: id, output: item["aggregatedOutput"]?.stringValue ?? "", failed: failed)
    }
}
