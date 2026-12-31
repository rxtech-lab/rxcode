import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func projectAutoUsesClaudeNativeReviewOnDirectAndResumedTurns() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let key = RuntimeIdentity(), project = UUID()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    _ = try await f.runtime.execute(.grant(key.id, RuntimePermission.invited))
    try FileManager.default.createDirectory(at: f.root.appendingPathComponent("workspaces/demo"),
                                            withIntermediateDirectories: true)
    _ = try await f.send(.link(id: project, folder: "demo"), from: key)
    _ = try f.client("claude", """
        exec /usr/bin/python3 -c '
        import json, signal, sys
        signal.alarm(15)
        prompt = json.loads(input())["message"]["content"][0]["text"]
        assert ("--resume" in sys.argv) == ("again" in prompt)
        assert sys.argv[sys.argv.index("--permission-mode") + 1] == "auto"
        assert "destructive operations" in sys.argv[sys.argv.index("--append-system-prompt") + 1]
        def send(**payload):
            print(json.dumps(payload), flush=True)
        send(type="system", subtype="init", session_id="session")
        send(type="control_request", request_id="delete",
             request=dict(subtype="can_use_tool", tool_name="Bash", input=dict(command="rm -rf src")))
        assert json.loads(input())["response"]["response"]["behavior"] == "deny"
        send(type="result", is_error=False, session_id="session")
        ' "$@"
        """)
    var previous: RuntimeRun?
    for prompt in ["first", "again"] {
        let submission = RuntimeSubmission(workspace: project, parent: previous?.id, provider: .claude,
                                           prompt: prompt, conversationID: previous?.conversationID)
        let run = try #require(try await f.send(.submit(submission), from: key).runs?.first)
        #expect(!run.isAssignment)
        let waiting = try await f.wait(run.id, for: .waiting)
        let pending = try #require(waiting.pending)
        #expect(pending.detail == "Bash rm -rf src")
        _ = try await f.send(.decide(run.id, approval: pending.id, allow: false), from: key)
        let done = try await f.wait(run.id, for: .completed)
        #expect(done.events.filter { $0.kind == .decision }.count == 1)
        previous = done
    }
}

/// Check the actual policy on both the delegated turn and a direct continuation.
/// A provider escalation must always reach the user, even for a familiar command.
@Test(arguments: ["auto", "ask", "restricted", "revoked"])
func projectAutoWorkerApprovals(scenario: String) async throws {
    let automatic = scenario == "auto"
    let isolated = scenario != "revoked"
    let f = try Fixture(isolated: isolated, terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    if isolated { try f.docker() }
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    let restricted = Set(RuntimePermission.allCases).subtracting([.approve])
    if scenario == "restricted" { _ = try await f.runtime.execute(.grant(key.id, restricted)) }
    let agent = try await f.agent(.codex)
    let project = UUID()
    let root = f.root.appendingPathComponent("workspaces/demo")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    _ = try await f.runtime.execute(.link(id: project, folder: "demo"))
    let reviewer = automatic || scenario == "revoked" ? "auto_review" : "user"
    let policy = reviewer == "auto_review" ? "on-request" : "untrusted"
    _ = try f.client("codex", """
        case "$PWD" in */workspaces/demo) ;; *) exec sleep 30 ;; esac
        exec /usr/bin/python3 -c '
        import json, signal, time, os
        signal.alarm(15)
        def send(**payload):
            print(json.dumps(payload), flush=True)
        def receive(method):
            frame = json.loads(input())
            assert frame["method"] == method
            return frame
        send(id=receive("initialize")["id"], result={})
        receive("initialized")
        resume = os.path.exists("resume")
        thread = receive("thread/resume" if resume else "thread/start")
        assert thread["params"]["approvalsReviewer"] == "\(reviewer)"
        assert thread["params"]["approvalPolicy"] == "\(policy)"
        assert ("destructive operations" in thread["params"]["developerInstructions"]) == ("\(reviewer)" == "auto_review")
        assert thread["params"]["sandbox"] == "\(isolated ? "danger-full-access" : "workspace-write")"
        send(id=thread["id"], result=dict(thread=dict(id="session")))
        if resume:
            assert thread["params"]["threadId"] == "session"
            send(id=receive("thread/inject_items")["id"], result={})
        turn = receive("turn/start")
        assert turn["params"]["approvalsReviewer"] == "\(reviewer)"
        assert turn["params"]["approvalPolicy"] == "\(policy)"
        assert turn["params"]["sandboxPolicy"]["type"] == "\(isolated ? "dangerFullAccess" : "workspaceWrite")"
        send(id=turn["id"], result=dict(turn=dict(id="turn", status="inProgress")))
        while not os.path.exists("ready"): time.sleep(.01)
        command = "/bin/sh -c " + repr("git status --short")
        if resume:
            command = "git reset --hard"
        send(id=41, method="item/commandExecution/requestApproval",
             params=dict(itemId="review", command=command, cwd=os.getcwd()))
        assert json.loads(input())["result"]["decision"] == "decline"
        send(method="turn/completed", params=dict(turn=dict(status="completed")))
        ' "$@"
        """)
    let request = RuntimeSubmission(agent: agent.id, provider: .codex, prompt: "Update the app",
                                    permissionMode: scenario == "ask" ? .ask : nil)
    let parent = try #require(try await f.send(.submit(request), from: key).runs?.first)
    _ = try await f.runtime.assignmentTool("ide__agent_spawn_subagent",
        ["project_id": .string(project.uuidString), "prompt": "Edit"], run: parent, device: key.id)
    let worker = try #require(await f.runtime.runs.values.first { $0.isAssignment })
    #expect(worker.submission.permissionMode == (scenario == "ask" ? .ask : .auto))
    if scenario == "revoked" { _ = try await f.runtime.execute(.grant(key.id, restricted)) }
    try Data().write(to: root.appendingPathComponent("ready"))
    let waiting = try await f.wait(worker.id, for: .waiting)
    let approval = try #require(waiting.pending)
    #expect(approval.detail == "Bash /bin/sh -c 'git status --short'")
    _ = try await f.runtime.execute(.decide(worker.id, approval: approval.id, allow: false))
    let done = try await f.wait(worker.id, for: .completed)
    #expect(done.events.filter { $0.kind == .decision }.count == 1)
    if automatic {
        // Reopening an agent-created project thread directly is a regular workspace turn.
        try Data().write(to: root.appendingPathComponent("resume"))
        let follow = RuntimeSubmission(workspace: project, parent: done.id, provider: .codex,
                                       prompt: "Continue", conversationID: done.conversationID)
        let next = try #require(try await f.send(.submit(follow), from: key).runs?.first)
        #expect(!next.isAssignment)
        let pending = try #require(try await f.wait(next.id, for: .waiting).pending)
        #expect(pending.detail == "Bash git reset --hard")
        _ = try await f.send(.decide(next.id, approval: pending.id, allow: false), from: key)
        _ = try await f.wait(next.id, for: .completed)
    }
    try await f.runtime.finish(parent.id, phase: .interrupted)
}
