import Foundation
import RuntimeProtocol
import RxCodeRuntimeCore
import Testing
@testable import RuntimeHost

@Test(.serialized, arguments: [RuntimeRun.Phase.running, .failed, .completed])
func agentChatRecoveryAfterRestart(_ phase: RuntimeRun.Phase) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let agent = try await f.agent(.claude)
    _ = try f.client("claude", """
        read -r prompt
        printf '%s\\n' "$prompt" >> prompts
        printf '%s\\n' "$*" >> launches
        echo '{"type":"system","subtype":"init","session_id":"fresh"}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Recovered"}]}}'
        echo '{"type":"result","is_error":false,"session_id":"fresh"}'
        """)
    let chat = UUID()
    var first = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "Earlier question"))
    first.conversationID = chat
    first.phase = .completed
    first.add(.text, "Earlier answer")
    first.add(.tool, "Private tool data")
    first.add(.decision, "Private decision")
    // A pre-upgrade journal has no agent transcript yet.
    try JSONEncoder().encode(first).write(to: f.root.appendingPathComponent("tasks/\(first.id).json"))
    var previous = RuntimeRun(submission: .init(agent: agent.id, parent: first.id, provider: .claude,
                                                prompt: "Shared link", conversationID: chat))
    previous.conversationID = chat
    previous.phase = phase
    previous.agentReadAt = .now
    previous.add(.text, "Partial response")
    previous.add(.status, "Internal status")
    try await f.runtime.persist(previous)
    var head = previous
    if phase == .running {
        // A second delivered request can still be queued when Linux restarts.
        head = RuntimeRun(submission: .init(agent: agent.id, parent: previous.id, provider: .claude,
                                           prompt: "Did you see it?", conversationID: chat))
        head.conversationID = chat
        try await f.runtime.persist(head)
    }
    var other = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "Other chat"))
    other.conversationID = UUID()
    other.phase = .completed
    try await f.runtime.persist(other)
    let host = try Runtime(root: f.root, providerDirectory: f.root)
    let folder = f.root.appendingPathComponent("agent-history/\(agent.id)/\(chat)")
    let copy = folder.appendingPathComponent("\(first.id).json")
    let saved = try String(contentsOf: copy, encoding: .utf8)
    #expect(saved.contains("Earlier question") && saved.contains("Earlier answer"))
    #expect(!saved.contains("Private") && !saved.contains("Other chat"))
    let partial = try String(contentsOf: folder.appendingPathComponent("\(previous.id).json"), encoding: .utf8)
    #expect(partial.contains("Partial response") && !partial.contains("Internal status"))
    if phase == .running {
        #expect(partial.contains("interrupted"))
        try Data("invalid".utf8).write(to: copy)
    }
    let next = RuntimeSubmission(agent: agent.id, parent: head.id, provider: .claude, prompt: "Continue", conversationID: chat)
    let accepted = try #require(try await host.execute(.submit(next)).runs?.first)
    let result = try await f.wait(accepted.id, for: .completed, on: host)
    #expect(result.submission == next && result.conversationID == chat && result.session == "fresh")
    #expect(try await host.execute(.submit(next)).runs?.first?.id == result.id)
    let working = f.root.appendingPathComponent("agents/\(agent.id)")
    let prompt = try String(contentsOf: working.appendingPathComponent("prompts"), encoding: .utf8)
    #expect(prompt.split(separator: "\n").count == 1)
    #expect(prompt.contains("Earlier question") && prompt.contains("Earlier answer"))
    #expect(prompt.contains("Shared link") && prompt.contains("Partial response"))
    #expect(prompt.contains("Did you see it?") == (phase == .running))
    #expect(prompt.contains("Current message:") && prompt.contains("Continue"))
    #expect(!prompt.contains("Private") && !prompt.contains("Internal status") && !prompt.contains("Other chat"))
    #expect(try String(contentsOf: copy, encoding: .utf8).contains("Earlier answer"))
    let again = try Runtime(root: f.root, providerDirectory: f.root)
    let history = try #require(try await again.execute(.history(chat, after: nil, event: 0, limit: 16)).runs)
    #expect(history.map(\.id) == [first.id, previous.id] + (phase == .running ? [head.id] : []) + [result.id])
    let follow = RuntimeSubmission(agent: agent.id, parent: result.id, provider: .claude, prompt: "Next", conversationID: chat)
    let resumed = try #require(try await again.execute(.submit(follow)).runs?.first)
    _ = try await f.wait(resumed.id, for: .completed, on: again)
    let launches = try String(contentsOf: working.appendingPathComponent("launches"), encoding: .utf8)
    #expect(launches.components(separatedBy: "--resume fresh").count == 2)
    let prompts = try String(contentsOf: working.appendingPathComponent("prompts"), encoding: .utf8)
    #expect(prompts.split(separator: "\n").count == 2 && !prompts.dropFirst(prompt.count).contains("Earlier answer"))
}

@Test func agentChatRecoveryRequiresTheSamePersonalConversation() throws {
    let agent = UUID(), chat = UUID()
    var head = RuntimeRun(submission: .init(agent: agent, provider: .codex, prompt: "First"))
    head.phase = .interrupted
    head.conversationID = chat
    func follow(_ conversation: UUID?, owner: UUID? = nil, workspace: UUID? = nil, delegate: UUID? = nil) -> RuntimeSubmission {
        .init(workspace: workspace, agent: owner ?? agent, parent: head.id, provider: .codex, prompt: "Second",
              delegatedBy: delegate, conversationID: conversation)
    }
    try ConversationState.validate(follow(chat), after: head)
    for invalid in [follow(nil), follow(UUID()), follow(chat, owner: UUID()), follow(chat, workspace: UUID()),
                    follow(chat, delegate: UUID())] {
        #expect(throws: RuntimeFailure.self) { try ConversationState.validate(invalid, after: head) }
    }
    head.automationID = UUID()
    #expect(throws: RuntimeFailure.self) { try ConversationState.validate(follow(chat), after: head) }
    for submission in [follow(chat, workspace: UUID()), follow(chat, delegate: UUID())] {
        var unrelated = RuntimeRun(submission: submission)
        unrelated.phase = .interrupted
        unrelated.conversationID = chat
        #expect(!unrelated.needsAgentChatRecovery)
    }
}

@Test(.serialized, arguments: [RuntimeProvider.codex, .claude, .opencode], [false, true])
func agentChatRecoveryWhenProviderRejectsResume(provider: RuntimeProvider, isolated: Bool) async throws {
    let f = try Fixture(isolated: isolated)
    defer { f.cleanup() }
    if isolated { try f.docker() }
    let agent = try await f.agent(provider)
    _ = try f.client(provider.rawValue, """
        exec /usr/bin/python3 -c '
        import json, os, signal, sys
        signal.alarm(10)
        def read():
            return json.loads(input())
        def reply(frame, **result):
            print(json.dumps(dict(id=frame["id"], result=result)), flush=True)
        def reject(frame, message):
            print(json.dumps(dict(id=frame["id"], error=dict(code=-32000, message=message))), flush=True)
        def record(value):
            with open("attempts", "a") as f:
                print(value, file=f)
        provider = "\(provider.rawValue)"
        if provider == "claude":
            prompt = input()
            if "--resume" in sys.argv:
                record("resume")
                if \(isolated ? "True" : "False"):
                    # Force stdout EOF before stderr, as can happen with separate pipe readers.
                    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
                    os.close(1)
                    signal.sigwait({signal.SIGTERM})
                print("No conversation found with session ID: missing", file=sys.stderr)
                sys.exit(1)
            record(prompt)
            print(json.dumps(dict(type="system", subtype="init", session_id="replacement")))
            print(json.dumps(dict(type="result", is_error=False, session_id="replacement")))
        elif provider == "codex":
            reply(read())
            assert read()["method"] == "initialized"
            start = read()
            if start["method"] == "thread/resume":
                record("resume")
                reject(start, "no rollout found for thread id missing")
                sys.exit()
            assert start["method"] == "thread/start"
            reply(start, thread=dict(id="replacement"))
            turn = read()
            record(turn["params"]["input"][0]["text"].replace(chr(10), " "))
            reply(turn, turn=dict(id="turn", status="inProgress"))
            print(json.dumps(dict(method="turn/completed", params=dict(turn=dict(status="completed")))))
        else:
            reply(read(), agentCapabilities=dict(loadSession=True))
            start = read()
            if start["method"] == "session/load":
                record("resume")
                reject(start, "Session unavailable")
                sys.exit()
            assert start["method"] == "session/new"
            reply(start, sessionId="replacement")
            prompt = read()
            record(json.dumps(prompt["params"]["prompt"]))
            reply(prompt, stopReason="end_turn")
        ' "$@"
        """)
    var previous = RuntimeRun(submission: .init(agent: agent.id, provider: provider, prompt: "Remember this"))
    previous.phase = .completed
    previous.conversationID = UUID()
    previous.session = "missing"
    previous.add(.text, "I remember")
    try await f.runtime.persist(previous)
    let next = RuntimeSubmission(agent: agent.id, parent: previous.id, provider: provider,
                                 prompt: "Current question", conversationID: previous.conversationID)
    let accepted = try #require(try await f.runtime.execute(.submit(next)).runs?.first)
    let completed = try await f.wait(accepted.id, for: .completed)
    #expect(completed.session == "replacement")
    #expect(completed.submission == next && completed.conversationID == previous.conversationID)
    let path = f.root.appendingPathComponent("agents/\(agent.id)/attempts")
    let attempts = try String(contentsOf: path, encoding: .utf8).split(separator: "\n")
    try #require(attempts.count == 2)
    #expect(attempts[0] == "resume")
    #expect(attempts[1].contains("Remember this") && attempts[1].contains("I remember"))
    #expect(attempts[1].contains("Current question"))
    let history = try await f.runtime.execute(.history(previous.id, after: nil, event: 0, limit: 16))
    #expect(history.runs?.map(\.id) == [previous.id, completed.id])
}

@Test(.serialized, arguments: [false, true])
func agentChatRecoveryNeverReplaysAmbiguousWork(acknowledged: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let agent = try await f.agent(.claude)
    _ = try f.client("claude", """
        read -r prompt
        echo launch >> attempts
        if [ "\(acknowledged)" = true ]; then
            echo '{"type":"system","subtype":"init","session_id":"saved"}'
            echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Already working"}]}}'
            echo "No conversation found with session ID: unrelated" >&2
        else
            echo "Lost connection" >&2
        fi
        exit 1
        """)
    var previous = RuntimeRun(submission: .init(agent: agent.id, provider: .claude, prompt: "Before"))
    previous.phase = .completed
    previous.conversationID = UUID()
    previous.session = "saved"
    try await f.runtime.persist(previous)
    let next = RuntimeSubmission(agent: agent.id, parent: previous.id, provider: .claude,
                                 prompt: "Run once", conversationID: previous.conversationID)
    let accepted = try #require(try await f.runtime.execute(.submit(next)).runs?.first)
    let failed = try await f.wait(accepted.id, for: .failed)
    #expect((failed.agentReadAt != nil) == acknowledged)
    let path = f.root.appendingPathComponent("agents/\(agent.id)/attempts")
    #expect(try String(contentsOf: path, encoding: .utf8) == "launch\n")
}

@Test func agentChatRecoveryBoundsContextAndKeepsTheFullTranscript() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let agent = UUID(), chat = UUID()
    let longMessage = "Beginning" + String(repeating: "x", count: 10_000) + "End"
    var last: UUID?
    for index in 1...5 {
        var turn = RuntimeRun(submission: .init(agent: agent, parent: last, provider: .codex,
                                                prompt: "\(index) " + longMessage, conversationID: chat))
        turn.conversationID = chat
        turn.phase = .interrupted
        try await f.runtime.persist(turn)
        last = turn.id
    }
    var next = RuntimeRun(submission: .init(agent: agent, parent: last, provider: .codex,
                                            prompt: "Next", conversationID: chat))
    next.conversationID = chat
    let messages = await f.runtime.recentMessages(before: next)
    #expect(messages.map(\.text.count).reduce(0, +) == 32_000)
    #expect(messages.first?.text.hasPrefix("2 Beginning") == true)
    #expect(messages.last?.text.hasSuffix("End") == true)
    let id = try #require(last)
    let head = try #require(await f.runtime.runs[id])
    let saved = await f.runtime.agentHistory.messages(for: head)
    #expect(saved.first?.text == "5 " + longMessage)
    let newChat = RuntimeRun(submission: .init(agent: agent, provider: .codex, prompt: "Start over"))
    #expect(await f.runtime.historyPrompt(before: newChat).isEmpty)
}
