import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

/// A scripted provider speaks the real SDK wire protocol. The isolation fixture
/// records the container invocation before forwarding to this executable.
@Test(arguments: [RuntimeProvider.claude, .codex], [false, true])
func sdkJobApprovalAndResume(provider: RuntimeProvider, isolated: Bool) async throws {
    let fixture = try Fixture(isolated: isolated)
    defer { fixture.cleanup() }
    if isolated { try fixture.docker() }
    _ = try fixture.client(provider.rawValue, """
        exec /usr/bin/python3 -c '
        import json, os, signal, sys
        signal.alarm(15)
        def send(**payload):
            print(json.dumps(payload), flush=True)
        def receive(method):
            frame = json.loads(input())
            assert frame["method"] == method
            return frame
        resume = os.path.exists("started")
        prompt = "again" if resume else "first"
        args = sys.argv[1:]
        if "\(provider.rawValue)" == "claude":
            assert args[args.index("--permission-prompt-tool")+1] == "stdio"
            assert "Check results" in args[args.index("--append-system-prompt")+1]
            assert "--settings" not in args and "--allowedTools" not in args
            assert ("--resume" in args) == resume
            if resume:
                assert args[args.index("--resume")+1] == "session"
                assert "--permission-mode" not in args
            else:
                assert args[args.index("--permission-mode")+1] == "auto"
            assert prompt in json.loads(input())["message"]["content"][0]["text"]
            send(type="system", subtype="init", session_id="session")
            send(type="control_request", request_id="approval",
                 request=dict(subtype="can_use_tool", tool_name="Bash", input=dict(command="check")))
            decision = json.loads(input())["response"]["response"]
            assert decision["behavior"] == ("deny" if resume else "allow")
            if not resume:
                assert decision["updatedInput"]["command"] == "check"
                send(type="assistant", message=dict(content=[
                    dict(type="tool_use", name="Bash", id="tool", input=dict(command="check"))]))
                send(type="user", message=dict(content=[
                    dict(type="tool_result", tool_use_id="tool", content="failed", is_error=True)]))
            send(type="assistant", message=dict(content=[dict(type="text", text=prompt)]))
            open("started", "w").close()
            send(type="result", is_error=False, session_id="session")
        else:
            assert args[:3] == ["app-server", "--listen", "stdio://"]
            send(id=receive("initialize")["id"], result={})
            receive("initialized")
            start = receive("thread/resume" if resume else "thread/start")
            policy, sandbox = ("\(isolated ? "untrusted" : "on-request")", "\(isolated ? "danger-full-access" : "workspace-write")")
            assert start["params"]["approvalPolicy"] == policy and start["params"]["sandbox"] == sandbox
            reviewer = "user" if resume else "auto_review"
            assert start["params"]["approvalsReviewer"] == reviewer
            assert "Check results" in start["params"]["developerInstructions"]
            assert start["params"].get("threadId") == ("session" if resume else None)
            send(id=start["id"], result=dict(thread=dict(id="session")))
            if resume:
                send(id=receive("thread/inject_items")["id"], result={})
            turn = receive("turn/start")
            assert turn["params"]["approvalPolicy"] == policy
            assert turn["params"]["approvalsReviewer"] == reviewer
            assert turn["params"]["sandboxPolicy"]["type"] == "\(isolated ? "dangerFullAccess" : "workspaceWrite")"
            assert turn["params"]["input"][0]["text"] == prompt
            send(id=turn["id"], result=dict(turn=dict(id="turn", status="inProgress")))
            send(id=42, method="item/commandExecution/requestApproval", params=dict(command="check"))
            assert json.loads(input())["result"]["decision"] == ("decline" if resume else "accept")
            if not resume:
                item = dict(type="commandExecution", id="tool", command="check")
                send(method="item/started", params=dict(item=item))
                send(method="item/completed", params=dict(item=dict(item, exitCode=1, aggregatedOutput="failed")))
            send(method="item/agentMessage/delta", params=dict(delta=prompt))
            open("started", "w").close()
            send(method="turn/completed", params=dict(turn=dict(status="completed")))
        ' "$@"
        """)
    let agent = RuntimeAgent(id: UUID(), name: "Review", instructions: "Check results", provider: provider, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    var previous: RuntimeRun?
    for prompt in ["first", "again"] {
        let submission = RuntimeSubmission(agent: agent.id, parent: previous?.id, provider: provider,
            prompt: prompt, permissionMode: previous == nil ? nil : .ask)
        let started = try await fixture.runtime.execute(.submit(submission))
        let id = try #require(started.runs?.first?.id)
        #expect(started.runs?.first?.agentReadAt == nil)
        let waiting = try await fixture.wait(id, for: .waiting)
        let readAt = try #require(waiting.agentReadAt)
        let approval = try #require(waiting.pending)
        #expect(approval.detail.contains("check"))
        let allow = previous == nil
        _ = try await fixture.runtime.execute(.decide(id, approval: approval.id, allow: allow))
        let run = try await fixture.wait(id, for: .completed)
        #expect(run.agentReadAt == readAt)
        #expect(run.session == "session")
        #expect(run.pending == nil)
        #expect(run.events.filter { $0.kind == .decision }.count == 1)
        #expect(run.events.filter { $0.kind == .text }.map(\.text).joined() == prompt)
        let tools = run.events.compactMap(\.tool)
        if let previous {
            #expect(run.conversationID == previous.conversationID)
            #expect(tools.isEmpty)
        } else {
            #expect(tools.contains { $0.id == "tool" && $0.inputJSON?.contains("check") == true })
            #expect(tools.contains { $0.id == "tool" && $0.failed == true && $0.output == "failed" })
        }
        previous = run
    }
    #expect(fixture.dockerLog().filter { $0.hasPrefix("run ") }.count == (isolated ? 2 : 0))
}

@Test(arguments: ["session", "replay", "thinking", "tool", "text", "success"])
func personalMessageReadRequiresProviderActivity(scenario: String) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    // Fail after a single provider signal to distinguish its receipt from successful completion.
    _ = try fixture.client("claude", """
        read -r prompt
        echo '{"type":"system","subtype":"init","session_id":"session"}'
        case "\(scenario)" in
            session) echo '{"type":"result","is_error":false,"origin":{"kind":"task-notification"}}' ;;
            replay) echo '{"type":"user","isReplay":true,"message":{"content":"hello"}}' ;;
            thinking) echo '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"private"}]}}' ;;
            tool) echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"1","name":"Read"}]}}' ;;
            text) echo '{"type":"assistant","message":{"content":[{"type":"text","text":"hello"}]}}' ;;
        esac
        echo '{"type":"result","is_error":\(scenario != "success")}'
        """)
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
    _ = try await fixture.runtime.execute(.saveAgent(agent))
    let submission = RuntimeSubmission(agent: agent.id, provider: .claude, prompt: "hello")
    let reply = try await fixture.runtime.execute(.submit(submission))
    let initial = try #require(reply.runs?.first)
    #expect(initial.agentReadAt == nil)
    let run = try await fixture.wait(initial.id, for: scenario == "success" ? .completed : .failed)
    #expect(run.session == "session")
    #expect((run.agentReadAt != nil) == (scenario != "session"))
    if scenario == "thinking" || scenario == "replay" {
        #expect(run.events.map(\.kind) == [.status])
    }
    let host = try Runtime(root: fixture.root)
    let page = try await host.execute(.history(run.id, after: run.id, event: run.events.count, limit: 1))
    let saved = try #require(page.runs?.first)
    #expect(saved.events.isEmpty)
    #expect(saved.agentReadAt == run.agentReadAt)
    let retry = try await host.execute(.submit(submission))
    #expect(retry.runs?.first?.id == run.id)
    #expect(retry.runs?.first?.agentReadAt == run.agentReadAt)
}

@Test(arguments: ["supported", "config", "unsupported", "restricted", "ask", "autoOnly", "bypassOnly"])
func sdkJobWorkspacePermissions(scenario: String) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let project = UUID()
    try FileManager.default.createDirectory(
        at: fixture.root.appendingPathComponent("workspaces/repo"), withIntermediateDirectories: true)
    _ = try await fixture.runtime.execute(.link(id: project, folder: "repo"))
    let key = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(key.id, setup: UUID())
    if scenario == "restricted" || scenario == "autoOnly" {
        _ = try await fixture.runtime.execute(.grant(key.id, [.status, .projects, .execute]))
    }
    _ = try fixture.client("opencode", """
        exec /usr/bin/python3 -c '
        import json, signal
        signal.alarm(15)
        def reply(method, **result):
            frame = json.loads(input())
            assert frame["method"] == method, frame
            print(json.dumps(dict(id=frame["id"], result=result)), flush=True)
            return frame["params"]
        scenario = "\(scenario)"
        reply("initialize", agentCapabilities={})
        if scenario in ("autoOnly", "bypassOnly"):
            active = "auto" if scenario == "autoOnly" else "bypass"
            reply("session/new", sessionId="job", modes=dict(currentModeId=active, availableModes=[dict(id=active)]))
        elif scenario == "config":
            options = [dict(value="default", name="Ask"), dict(value="auto", name="Auto")]
            policy = dict(id="policy", category="mode", type="select", currentValue="default", options=options)
            reply("session/new", sessionId="job", configOptions=[policy])
            mode = reply("session/set_config_option")
            assert mode["value"] == "auto" and mode["configId"] == "policy"
        else:
            modes = [dict(id="default", name="Ask"), dict(id="bypass", name="Bypass")]
            if scenario != "unsupported":
                modes.append(dict(id="auto", name="Auto"))
            current = "auto" if scenario == "ask" else "default"
            reply("session/new", sessionId="job", modes=dict(currentModeId=current, availableModes=modes))
            if scenario == "supported":
                assert reply("session/set_mode")["modeId"] == "auto"
            elif scenario == "ask":
                assert reply("session/set_mode")["modeId"] == "default"
        reply("session/prompt", stopReason="end_turn")
        ' "$@"
        """)
    let mode: RuntimePermissionMode? = switch scenario {
    case "ask": .ask
    case "restricted": .auto
    default: nil
    }
    let submission = RuntimeSubmission(workspace: project, provider: .opencode, prompt: "hello", permissionMode: mode)
    let reply = try await fixture.send(.submit(submission), from: key)
    let run = try #require(reply.runs?.first)
    #expect(run.submission == submission)
    if scenario == "autoOnly" || scenario == "bypassOnly" {
        let rejected = try await fixture.wait(run.id, for: .failed)
        #expect(rejected.session == nil)
        return
    }
    let completed = try await fixture.wait(run.id, for: .completed)
    #expect(completed.agentReadAt == nil)
    #expect(completed.session == "job")
    let retry = RuntimeSubmission(id: submission.id, workspace: project, provider: .opencode,
        prompt: submission.prompt, conversationID: run.conversationID, permissionMode: mode)
    #expect(try await fixture.send(.submit(retry), from: key).runs?.first?.id == run.id)
}
