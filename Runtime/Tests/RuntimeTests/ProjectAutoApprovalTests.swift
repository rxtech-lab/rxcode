import Foundation
import RuntimeProtocol
import RxAgentCore
import Testing
@testable import RuntimeHost

private let inspection = #"/bin/sh -lc "git status --short; ls node_modules/next/dist/docs/app/getting-started; head -80 node_modules/next/dist/docs/app/getting-started/server-and-client-components.md; cat actions/admin/users.ts""#

@Test func projectAutoChecksTheEntireShellCommand() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let review = ProjectAutoApproval(root: f.root)
    for command in [inspection, "git status -sb && ls -la", "rg -n Admin app | head -n 30",
                    "/bin/bash -lc 'pwd; git diff --stat'", "sed -n '1,90p' src/main.swift", "cat ./README.md"] {
        #expect(review.allowsCommand(command), "Expected routine inspection: \(command)")
    }
    for command in [
        "", "git status; rm -rf src", "git -c alias.x=bad status", "git diff --output=file",
        "git push", "git reset --hard", "cat a > b", "ls & whoami", "ls\nrm a", "cat $(id)",
        "cat <(curl URL)", "rg --pre=sh x", "sed -n '1e id' src", "find . -exec echo x", "git status | sh",
        "cat .env", "cat ../file", "cat /etc/passwd", "cat ~/.ssh/id_rsa", "ls && cat .git/config",
        "ls; curl example.org", "sudo ls", "./ls", "npm run build", "python -c pass", "ls; ; ls",
        "/bin/sh -lc 'git status; rm file'", "/bin/sh -lc 'ls' extra", "/bin/sh -lc 'cat $HOME/a'",
        #"/bin/sh -lc "ls"; git push; echo """#, "sh -c 'bash -c ls'", "sh -lc 'ls"
    ] {
        #expect(!review.allowsCommand(command), "Expected review: \(command)")
    }
}

@Test func projectAutoChecksAllFilesAndRequiresUnambiguousRequests() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let root = f.root.appendingPathComponent("project")
    let files = FileManager.default
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("App.swift"))
    try files.createSymbolicLink(at: root.appendingPathComponent("outside"), withDestinationURL: f.root)
    try files.createSymbolicLink(at: root.appendingPathComponent("-n"), withDestinationURL: f.root)
    try files.createSymbolicLink(atPath: root.path + "/dangling", withDestinationPath: "../missing")
    try files.linkItem(at: f.root.appendingPathComponent("config.json"), to: root.appendingPathComponent("alias"))
    let review = ProjectAutoApproval(root: root)
    let run = RuntimeRun(submission: .init(workspace: UUID(), provider: .claude, prompt: "Work"))
    func allows(_ name: String, _ input: [String: JSONValue]) -> Bool {
        review.allows(.init(id: "id", toolName: name, toolInput: input, mode: .auto), in: run)
    }
    #expect(allows("Write", ["file_path": "src/new.swift", "content": "hello"]))
    #expect(allows("Edit", ["file_path": .string(root.path + "/App.swift")]))
    #expect(allows("Read", ["file_path": "./App.swift"]))
    #expect(allows("MultiEdit", ["file_path": "App.swift", "edits": [["file_path": "Other.swift"]]]))
    for path in ["", ".", "../config.json", ".git/config", "src/.env", "outside/new", "dangling", "alias",
                 root.path + "-other/file", "/etc/hosts", "new/../.env", "x\0y", "outside/\u{301}new", "private.pem"] {
        #expect(!allows("Write", ["file_path": .string(path)]))
        #expect(!allows("MultiEdit", ["file_path": "App.swift", "edits": [["file_path": .string(path)]]]))
    }
    #expect(!review.allowsCommand("cat outside/config.json"))
    #expect(!review.allowsCommand("cat -- -n"))
    #expect(!allows("Edit", ["reason": "Edit project"]))
    #expect(!allows("Write", ["file_path": "App.swift", "command": "rm file"]))
    #expect(!allows("Bash", ["command": "ls", "cwd": "/"]))
    #expect(!allows("Bash", ["command": "ls", "additionalPermissions": ["network": true]]))
    #expect(!allows("Bash", ["command": "ls", "networkApprovalContext": ["host": "example.org"]]))
    #expect(!allows("Bash", ["command": "ls", "cmd": "rm file"]))
    #expect(!allows("mcp__tools__Bash", ["command": "ls"]))
    #expect(!allows("AskUserQuestion", ["command": "ls"]))
}

@Test func projectAutoRequiresMatchingCodexChangesWithoutMovesOrDeletes() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let review = ProjectAutoApproval(root: f.root)
    var run = RuntimeRun(submission: .init(workspace: UUID(), provider: .codex, prompt: "Work"))
    let request = PermissionRequest(id: "patch", toolName: "Edit", toolInput: ["itemId": "patch"], mode: .default)
    #expect(!review.allows(request, in: run))
    let add: JSONValue = ["path": "page.tsx", "kind": ["type": "add"]]
    func append(_ changes: [JSONValue]) throws {
        let data = try JSONEncoder().encode(["changes": changes])
        let tool = RuntimeToolEvent(id: "patch", name: "Edit", inputJSON: String(decoding: data, as: UTF8.self))
        run.events.append(.init(id: run.events.count + 1, kind: .tool, text: "Edit", tool: tool))
    }
    try append([add])
    #expect(review.allows(request, in: run))
    let grant = PermissionRequest(id: "patch", toolName: "Edit",
                                  toolInput: ["itemId": "patch", "grantRoot": "/"], mode: .default)
    #expect(!review.allows(grant, in: run))
    for change: JSONValue in [
        ["path": "../file", "kind": ["type": "add"]], ["path": "file", "kind": ["type": "delete"]],
        ["path": "file", "kind": ["type": "update", "move_path": "../other"]]
    ] {
        try append([add, change])
        #expect(!review.allows(request, in: run))
    }
}

/// Exercise the SDK and the same host-created project thread as personal chat.
@Test(arguments: ["auto", "ask", "restricted", "revoked"])
func projectAutoWorkerApprovals(scenario: String) async throws {
    let automatic = scenario == "auto"
    let f = try Fixture(isolated: automatic, terminalAdapter: "#!/bin/sh\nexit 1")
    defer { f.cleanup() }
    if automatic { try f.docker() }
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
        thread = receive("thread/start")
        assert thread["params"]["approvalsReviewer"] == "\(reviewer)"
        send(id=thread["id"], result=dict(thread=dict(id="session")))
        turn = receive("turn/start")
        assert turn["params"]["approvalsReviewer"] == "\(reviewer)"
        send(id=turn["id"], result=dict(turn=dict(id="turn", status="inProgress")))
        while not os.path.exists("ready"): time.sleep(.01)
        send(id=41, method="item/commandExecution/requestApproval",
             params=dict(itemId="inspect", command=\(String(reflecting: inspection)), cwd=\(String(reflecting: root.path))))
        if "\(scenario)" == "auto":
            assert json.loads(input())["result"]["decision"] == "accept"
            changes = [dict(path="app/page.tsx", kind=dict(type="update", move_path=None), diff="example")]
            send(method="item/started", params=dict(item=dict(type="fileChange", id="edit", changes=changes)))
            send(id=42, method="item/fileChange/requestApproval", params=dict(itemId="edit", grantRoot=None))
            assert json.loads(input())["result"]["decision"] == "accept"
            send(id=43, method="item/commandExecution/requestApproval", params=dict(command="git status; git push"))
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
    #expect(approval.detail == "Bash " + (automatic ? "git status; git push" : inspection))
    _ = try await f.runtime.execute(.decide(worker.id, approval: approval.id, allow: false))
    let done = try await f.wait(worker.id, for: .completed)
    #expect(done.events.filter { $0.kind == .decision }.count == 1)
    try await f.runtime.finish(parent.id, phase: .interrupted)
}
