import Foundation
import RuntimeProtocol
import RxCodeRuntimeCore
import Testing

@testable import RuntimeHost

private let offerSDP = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n"

/// A scripted app server that speaks the realtime part of the Codex protocol.
private func realtimeCodex(_ body: String) -> String {
    """
    exec /usr/bin/python3 -c '
    import json, os, signal, sys, time
    signal.alarm(20)
    def send(**payload):
        print(json.dumps(payload), flush=True)
    def receive(method):
        frame = json.loads(input())
        assert frame["method"] == method, frame
        return frame
    def said(role, text):
        send(method="thread/realtime/transcript/done", params=dict(threadId="voice", role=role, text=text))
    assert sys.argv[1:4] == ["app-server", "--listen", "stdio://"]
    start = receive("initialize")
    assert start["params"]["capabilities"]["experimentalApi"]
    send(id=start["id"], result={})
    receive("initialized")
    thread = json.loads(input())
    \(body)
    ' "$@"
    """
}

private let answers = """
send(id=thread["id"], result=dict(thread=dict(id="voice")))
call = receive("thread/realtime/start")
params = call["params"]
assert params["threadId"] == "voice" and params["version"] == "v3" and params["outputModality"] == "audio"
assert params["transport"]["type"] == "webrtc" and params["transport"]["sdp"].startswith("v=0")
items = params["initialItems"]
assert items[0]["role"] == "developer" and "You are Scout" in items[0]["text"]
send(id=call["id"], result={})
send(method="thread/realtime/started", params=dict(threadId="voice"))
send(method="thread/realtime/sdp", params=dict(threadId="voice", sdp="v=0 answer"))
"""

private extension Fixture {
    func scout(_ provider: RuntimeProvider = .codex) async throws -> RuntimeAgent {
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review builds", provider: provider, model: nil)
        _ = try await runtime.execute(.saveAgent(agent))
        return agent
    }

    func poll(_ id: UUID, until done: (RuntimeCallState) -> Bool) async throws -> RuntimeCallState {
        for _ in 0..<200 {
            if let call = try await runtime.execute(.call(.poll(id))).call, done(call) { return call }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw RuntimeFailure("Call did not reach the expected state")
    }

    func run(_ id: UUID, where done: (RuntimeRun) -> Bool) async throws -> RuntimeRun {
        for _ in 0..<200 {
            if let run = try await runtime.execute(.fetch(id, after: 0)).runs?.first, done(run) { return run }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw RuntimeFailure("Run did not reach the expected state")
    }
}

@Test(arguments: [false, true])
func voiceCallUsesCodexRealtime(isolated: Bool) async throws {
    let fixture = try Fixture(isolated: isolated)
    defer { fixture.cleanup() }
    if isolated { try fixture.docker() }
    _ = try fixture.client("codex", realtimeCodex("""
        assert thread["method"] == "thread/start"
        assert thread["params"]["approvalPolicy"] == ("\(isolated ? "untrusted" : "on-request")")
        assert "Review builds" in thread["params"]["developerInstructions"]
        \(answers)
        said("user", "Check the build")
        send(id=7, method="item/commandExecution/requestApproval", params=dict(command="make"))
        assert json.loads(input())["result"]["decision"] == "accept"
        item = dict(type="commandExecution", id="tool", command="make")
        send(method="item/started", params=dict(item=item))
        send(method="item/completed", params=dict(item=dict(item, exitCode=0, aggregatedOutput="ok", error=None)))
        said("assistant", "The build passes.")
        said("assistant", "The build passes.")
        time.sleep(15)
        """))
    let agent = try await fixture.scout()
    let offer = RuntimeCallOffer(id: UUID(), agent: agent.id, sdp: offerSDP)
    let started = try await fixture.runtime.execute(.call(.start(offer)))
    let run = try #require(started.runs?.first)
    #expect(run.isVoiceCall && run.isPersonalAgentMessage)
    #expect(started.call?.answer == nil)
    // A lost acknowledgement must not open a second session.
    #expect(try await fixture.runtime.execute(.call(.start(offer))).runs?.first?.id == run.id)

    let connected = try await fixture.poll(offer.id) { $0.answer != nil }
    #expect(connected.answer == "v=0 answer")
    let approval = try #require(try await fixture.wait(run.id, for: .waiting).pending)
    #expect(approval.detail == "Bash make")
    _ = try await fixture.runtime.execute(.decide(run.id, approval: approval.id, allow: true))
    let live = try await fixture.run(run.id) { $0.spoken.count == 2 }
    #expect(live.phase == .running && live.session == "voice")
    #expect(live.spoken.map(\.text) == ["Check the build", "The build passes."])
    #expect(live.spoken.map(\.fromUser) == [true, nil])
    #expect(live.events.contains { $0.tool?.output == "ok" && $0.tool?.failed == false })

    #expect(try await fixture.runtime.execute(.call(.end(offer.id))).call?.phase == .completed)
    #expect(try await fixture.runtime.execute(.call(.poll(offer.id))).call?.phase == .completed)
    let saved = try #require(try await fixture.runtime.execute(.fetch(run.id, after: 0)).runs?.first)
    #expect(saved.phase == .completed && saved.spoken.count == 2)
    #expect(fixture.dockerLog().filter { $0.hasPrefix("run ") }.count == (isolated ? 1 : 0))
}

@Test func voiceCallContinuesTheWrittenConversation() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    _ = try fixture.client("codex", realtimeCodex("""
        if thread["method"] == "thread/start":
            send(id=thread["id"], result=dict(thread=dict(id="chat")))
        elif "voice call" in thread["params"]["developerInstructions"]:
            assert thread["params"]["threadId"] == "voice"
            assert "User: Ship it" in thread["params"]["developerInstructions"]
            send(id=thread["id"], result=dict(thread=dict(id="voice")))
            inject = receive("thread/inject_items")
            send(id=inject["id"], result={})
        else:
            assert thread["params"]["threadId"] == "chat"
            \(answers.replacingOccurrences(of: "\n", with: "\n    "))
            assert [i["text"] for i in items[1:]] == ["Hello", "Hi there"], items
            said("user", "Ship it")
            time.sleep(15)
        turn = receive("turn/start")
        send(id=turn["id"], result=dict(turn=dict(id="turn", status="inProgress")))
        send(method="item/agentMessage/delta", params=dict(delta="Hi there"))
        send(method="turn/completed", params=dict(turn=dict(status="completed")))
        """))
    let agent = try await fixture.scout()
    let first = try await fixture.runtime.execute(.submit(.init(agent: agent.id, provider: .codex, prompt: "Hello")))
    let chat = try await fixture.wait(#require(first.runs?.first?.id), for: .completed)
    let offer = RuntimeCallOffer(id: UUID(), agent: agent.id, parent: chat.id,
                                 conversationID: chat.conversationID, sdp: offerSDP)
    let call = try #require(try await fixture.runtime.execute(.call(.start(offer))).runs?.first)
    _ = try await fixture.run(call.id) { $0.spoken.count == 1 }
    _ = try await fixture.runtime.execute(.call(.end(offer.id)))
    let next = try await fixture.runtime.execute(.submit(.init(agent: agent.id, parent: call.id, provider: .codex,
        prompt: "Done?", conversationID: chat.conversationID)))
    let reply = try await fixture.wait(#require(next.runs?.first?.id), for: .completed)
    #expect(reply.conversationID == chat.conversationID)
}

@Test func voiceCallKeepsAnotherClientsSession() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    _ = try fixture.client("claude", "exit 1")
    _ = try fixture.client("codex", realtimeCodex("assert thread[\"method\"] == \"thread/start\"\n" + answers + "\ntime.sleep(15)"))
    let agent = try await fixture.scout(.claude)
    let offer = RuntimeCallOffer(id: UUID(), agent: agent.id, sdp: offerSDP)
    let run = try #require(try await fixture.runtime.execute(.call(.start(offer))).runs?.first)
    _ = try await fixture.poll(offer.id) { $0.answer != nil }
    _ = try await fixture.runtime.execute(.call(.end(offer.id)))
    let ended = try await fixture.wait(run.id, for: .completed)
    #expect(ended.session == nil && ended.submission.provider == .claude)
    // The agent's own client can still answer the next message.
    try ConversationState.validate(.init(agent: agent.id, parent: run.id, provider: .claude, prompt: "Hi",
                                         conversationID: run.conversationID), after: ended)
}

@Test func voiceCallFailsAndExpires() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let phone = RuntimeIdentity(), other = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    _ = try await fixture.runtime.bootstrap(other.id, setup: UUID())
    let agent = try await fixture.scout()
    func offer() -> RuntimeCallOffer { .init(id: UUID(), agent: agent.id, sdp: offerSDP) }
    #expect(try await fixture.send(.call(.start(offer())), from: phone).error?.contains("Install Codex") == true)

    let script = try fixture.client("codex", realtimeCodex("send(id=thread[\"id\"], error=dict(code=-32601, message=\"secret\"))"))
    let rejected = offer()
    #expect(try await fixture.send(.call(.start(rejected)), from: phone).error == nil)
    let failed = try await { () -> RuntimeCallState in
        for _ in 0..<200 {
            if let call = try await fixture.send(.call(.poll(rejected.id)), from: phone).call, !call.phase.active { return call }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw RuntimeFailure("Call did not fail")
    }()
    #expect(failed.phase == .failed && failed.failure?.contains("Codex") == true)
    #expect(failed.failure?.contains("secret") == false)
    #expect(try await fixture.send(.call(.start(.init(id: UUID(), agent: agent.id, sdp: "nope"))), from: phone).error != nil)

    _ = script
    _ = try fixture.client("codex", realtimeCodex(answers + "\ntime.sleep(15)"))
    await fixture.runtime.setCallLease(0.5)
    let lost = offer()
    let run = try #require(try await fixture.send(.call(.start(lost)), from: phone).runs?.first)
    // Only the calling device can follow or end it.
    #expect(try await fixture.send(.call(.poll(lost.id)), from: other).error != nil)
    #expect(try await fixture.send(.call(.end(lost.id)), from: other).error != nil)
    #expect(try await fixture.wait(run.id, for: .completed).isVoiceCall)
    _ = try await fixture.runtime.execute(.grant(phone.id, [.status, .projects]))
    #expect(try await fixture.send(.call(.start(offer())), from: phone).error == "Device lacks permission")
}

private extension Runtime {
    func setCallLease(_ value: TimeInterval) { callLease = value }
}

/// Signals a real call through the signed-in Codex on this machine. The offer has no
/// peer behind it, so no audio is captured or played.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_LIVE_CALL"] == "1"))
func liveVoiceCallAnswers() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let codex = try #require(Workspace.executable("codex"))
    _ = try fixture.client("codex", "exec '\(codex.path)' \"$@\"")
    let agent = try await fixture.scout()
    let hash = (0..<32).map { String(format: "%02X", $0 * 7 % 256) }.joined(separator: ":")
    let sdp = [
        "v=0", "o=- 4611731400430051336 2 IN IP4 127.0.0.1", "s=-", "t=0 0", "a=group:BUNDLE 0 1",
        "a=msid-semantic: WMS voice", "m=audio 9 UDP/TLS/RTP/SAVPF 111", "c=IN IP4 0.0.0.0",
        "a=rtcp:9 IN IP4 0.0.0.0", "a=ice-ufrag:abcd", "a=ice-pwd:abcdefghijklmnopqrstuvwx",
        "a=fingerprint:sha-256 " + hash, "a=setup:actpass", "a=mid:0", "a=sendrecv", "a=msid:voice mic",
        "a=rtcp-mux", "a=rtpmap:111 opus/48000/2", "a=fmtp:111 minptime=10;useinbandfec=1",
        "a=ssrc:1001 cname:rxcode", "m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "c=IN IP4 0.0.0.0",
        "a=ice-ufrag:abcd", "a=ice-pwd:abcdefghijklmnopqrstuvwx", "a=fingerprint:sha-256 " + hash,
        "a=setup:actpass", "a=mid:1", "a=sctp-port:5000", "a=max-message-size:262144", "",
    ].joined(separator: "\r\n")
    let offer = RuntimeCallOffer(id: UUID(), agent: agent.id, sdp: sdp)
    _ = try await fixture.runtime.execute(.call(.start(offer)))
    var state = try await fixture.poll(offer.id) { $0.answer != nil || !$0.phase.active }
    #expect(state.answer?.contains("m=audio") == true, "\(state.failure ?? "no failure")")
    state = try #require(try await fixture.runtime.execute(.call(.end(offer.id))).call)
    #expect(state.phase == .completed)
}
