import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
struct CommitHookFixture {
    let root: URL
    let project: Project
    let app: AppState
    let tree: GitWorkingTree

    static func make(in test: XCTestCase) async throws -> Self {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        test.addTeardownBlock { try FileManager.default.removeItem(at: root) }
        for args in [["init", "-b", "feature/search"], ["config", "user.name", "Fixture"],
                     ["config", "user.email", "fixture@example.test"], ["config", "commit.gpgSign", "false"],
                     ["config", "core.hooksPath", "/dev/null"]] {
            _ = try await GitHelper.readOutput(args, at: root.path)
        }
        try "let limit = 42\n".write(to: root.appending(path: "Search.swift"), atomically: true, encoding: .utf8)
        _ = try await GitHelper.readOutput(["add", "Search.swift"], at: root.path)
        guard case .ready(let tree) = await RepositoryState.load(at: root.path) else {
            throw GitCommitHookError("Could not open the test repository.")
        }
        let project = Project(name: "Reader", path: root.path)
        let workspace = AppWorkspace(id: UUID().uuidString, name: "Hooks", createdAt: .now, updatedAt: .now)
        let app = AppState(core: AppCore(), workspace: workspace, persistence: MockAppStatePersistence(), startBackgroundServices: false)
        app.threadStore = .inMemory()
        app.projects = [project]
        return Self(root: root, project: project, app: app, tree: tree)
    }

    func bash(_ name: String, _ command: String) -> HookProfile {
        HookProfile(projectId: project.id, name: name, trigger: .beforeCommit, bash: .init(command: command))
    }

    func run(_ attempt: GitCommitHookRun) async -> Bool {
        await attempt.run(in: app, project: project, tree: tree, amend: nil, message: "Add search")
    }
}

@MainActor
final class GitCommitHookTests: XCTestCase {
    func testLargeBashOutputKeepsFinalErrorAndLaunchFailureReturns() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let run = GitCommitHookRun(hooks: [f.bash("Check", "head -c 200000 /dev/zero; echo final >&2; exit 1")])
        let passed = await f.run(run)
        XCTAssertFalse(passed)
        XCTAssertTrue(run.failure?.hasSuffix("final\n") == true)
        XCTAssertLessThan(run.failure?.utf8.count ?? Int.max, 66_000)
        var broken = f.bash("Invalid", "echo ignored")
        broken.bash.workingDirectory = "no-such-directory"
        let invalid = GitCommitHookRun(hooks: [broken])
        let started = await f.run(invalid)
        XCTAssertFalse(started)
        XCTAssertTrue(invalid.failure?.contains("Failed to start") == true)
    }

    func testRunsEnabledChecksInOrderAndStopsOnFirstError() async throws {
        let f = try await CommitHookFixture.make(in: self)
        var disabled = f.bash("Disabled", "exit 2")
        disabled.enabled = false
        var session = f.bash("Session", "exit 3")
        session.trigger = .afterSessionStop
        var first = f.bash("Start", #"[[ -n "$BASH_VERSION" && "$HOOK" == "yes" ]] && echo start > log"#)
        first.bash.environments = [.init(name: "Test", manualVars: [.init(key: "HOOK", value: "yes")])]
        let run = GitCommitHookRun(hooks: [
            session, disabled, first, f.bash("Fail", "echo failed >&2; exit 7"), f.bash("Skipped", "echo last >> log")
        ])
        let passed = await f.run(run)
        XCTAssertFalse(passed)
        XCTAssertEqual(run.index, 1)
        XCTAssertEqual(run.hooks.count, 3)
        XCTAssertTrue(run.failure?.contains("status 7") == true)
        XCTAssertTrue(run.failure?.contains("failed") == true)
        XCTAssertEqual(try String(contentsOf: f.root.appending(path: "log"), encoding: .utf8), "start\n")
    }

    func testIndexChangeBlocksCommitEvenOnSuccess() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let run = GitCommitHookRun(hooks: [f.bash("Restage", "echo edited > Search.swift && git add Search.swift")])
        let passed = await f.run(run)
        XCTAssertFalse(passed)
        XCTAssertTrue(run.failure?.contains("staged files") == true)
        let head = await GitHelper.headCommit(at: f.root.path)
        XCTAssertNil(head)
    }

    func testCancellationStopsCommandAndRemainingHooks() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let run = GitCommitHookRun(hooks: [f.bash("Build", "echo building; exec sleep 30"), f.bash("Next", "exit 1")])
        let task = Task { await f.run(run) }
        let deadline = ContinuousClock.now + .seconds(8)
        while run.detail.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(run.detail, "building")
        task.cancel()
        let passed = await task.value
        XCTAssertFalse(passed)
        XCTAssertNil(run.failure)
        XCTAssertEqual(run.index, 0)
    }

    func testLintChecksProposedPathsAndSurfacesFindings() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let executable = f.root.appending(path: "test-lint")
        let script = """
        #!/bin/zsh
        set -eu
        read -r line
        id=$(echo "$line" | /usr/bin/plutil -extract id raw -o - -)
        scan=$(echo "$line" | /usr/bin/plutil -extract params.scanId raw -o - -)
        file=$(echo "$line" | /usr/bin/plutil -extract params.paths.0 raw -o - -)
        printf '{"id":%s,"result":{"scanId":"%s","exitCode":1,"findings":[{"path":"%s","rule":"limit","severity":"error","message":"Too large","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}}}]}}\\n' "$id" "$scan" "$file"
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let hook = HookProfile(projectId: f.project.id, name: "Lint", trigger: .beforeCommit, action: .lint)
        let run = GitCommitHookRun(hooks: [hook])
        let passed = await run.run(in: f.app, project: f.project, tree: f.tree, amend: nil,
                                   message: "Add search", lint: FlowcyLintRunner { executable })
        XCTAssertFalse(passed)
        XCTAssertTrue(run.failure?.contains("Search.swift:1:1") == true, run.failure ?? "")
        XCTAssertTrue(run.failure?.contains("Too large") == true)
    }

    func testAgentChatUsesSelectedCheckoutAndSkipsSessionHooks() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let backend = MockAgentBackend()
        f.app.agentBackendOverrides[.claudeCode] = backend
        let id = UUID().uuidString
        await backend.enqueueScript([
            .systemInit(sessionId: id), .assistantText("Looks good.\nREVIEW_RESULT: PASS"), .result(sessionId: id)
        ], forCwd: f.tree.root)
        let model = try XCTUnwrap(f.app.codingModelSections.first { $0.provider == .claudeCode }?.models.first)
        let hook = HookProfile(projectId: f.project.id, name: "Review", trigger: .beforeCommit, action: .agentChat,
                               agentChat: .init(prompt: "Review the limit.", model: model.key))
        var project = f.project
        project.path = f.root.deletingLastPathComponent().path
        f.app.projects = [project]
        let run = GitCommitHookRun(hooks: [hook])
        let passed = await run.run(in: f.app, project: project, tree: f.tree, amend: nil, message: "Add search")
        XCTAssertTrue(passed, run.failure ?? "")
        let requests = await backend.receivedRequests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.cwd, f.tree.root)
        XCTAssertTrue(request.prompt.contains("Review the limit."))
        XCTAssertTrue(request.prompt.contains("Add search"))
        XCTAssertTrue(request.prompt.contains("+let limit = 42"))
        XCTAssertTrue(f.app.allSessionSummaries.contains { $0.threadLabel == "Before Commit" && $0.skipHooks })
    }

    func testAgentRequiresExplicitUnambiguousFinalApproval() {
        for text in ["", "Almost done", "REVIEW_RESULT: FAIL", "REVIEW_RESULT: PASS\nWait",
                     "REVIEW_RESULT: FAIL\nREVIEW_RESULT: PASS"] {
            XCTAssertThrowsError(try AppState.requireCommitApproval(text))
        }
        XCTAssertNoThrow(try AppState.requireCommitApproval("Reviewed\nREVIEW_RESULT: PASS\n"))
    }

    func testStoppingAgentCheckInterruptsItsThread() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let backend = MockAgentBackend()
        f.app.agentBackendOverrides[.claudeCode] = backend
        let id = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: id), .result(sessionId: id, delay: 20)], forCwd: f.tree.root)
        let model = try XCTUnwrap(f.app.codingModelSections.first { $0.provider == .claudeCode }?.models.first)
        let hook = HookProfile(projectId: f.project.id, name: "Review", trigger: .beforeCommit, action: .agentChat,
                               agentChat: .init(model: model.key))
        let run = GitCommitHookRun(hooks: [hook])
        let task = Task { await f.run(run) }
        let deadline = ContinuousClock.now + .seconds(6)
        while f.app.sessionStates[id]?.isStreaming != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(f.app.sessionStates[id]?.isStreaming == true)
        task.cancel()
        let passed = await task.value
        XCTAssertFalse(passed)
        XCTAssertNil(run.failure)
        while f.app.sessionStates[id]?.isStreaming == true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(f.app.sessionStates[id]?.isStreaming == true)
    }

    func testAmendReviewsOriginalFilesWithoutLintingUnstagedChanges() async throws {
        let f = try await CommitHookFixture.make(in: self)
        f.app.setHookProfiles([f.bash("UI only", "exit 1")], for: f.project.id)
        let error = await GitHelper.commit(message: "Initial", at: f.root.path)
        XCTAssertNil(error)
        guard case .ready(let tree) = await RepositoryState.load(at: f.root.path) else { return XCTFail("Missing checkout") }
        let head = try XCTUnwrap(tree.headCommit)
        let draft = await GitAmendDraft.load(head: head, branch: tree.head, at: tree.root)
        let snapshot = try await CommitSnapshot(tree: tree, amend: XCTUnwrap(draft))
        let paths = try await snapshot.lintPaths()
        XCTAssertEqual(paths, ["Search.swift"])
        try "Different".write(to: f.root.appending(path: "Search.swift"), atomically: true, encoding: .utf8)
        let runner = f.root.appending(path: "verify-lint")
        try """
        #!/bin/zsh
        set -eu
        read -r line
        id=$(echo "$line" | /usr/bin/plutil -extract id raw -o - -)
        scan=$(echo "$line" | /usr/bin/plutil -extract params.scanId raw -o - -)
        folder=$(echo "$line" | /usr/bin/plutil -extract params.root raw -o - -)
        grep -q 'let limit = 42' "$folder/Search.swift"
        printf '{"id":%s,"result":{"scanId":"%s","exitCode":0}}\\n' "$id" "$scan"
        """.write(to: runner, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)
        let hook = HookProfile(projectId: f.project.id, name: "Lint", trigger: .beforeCommit, action: .lint)
        let run = GitCommitHookRun(hooks: [hook])
        let passed = await run.run(in: f.app, project: f.project, tree: tree, amend: draft,
                                   message: "Amended", lint: FlowcyLintRunner { runner })
        XCTAssertTrue(passed, run.failure ?? "")
        XCTAssertEqual(try String(contentsOf: f.root.appending(path: "Search.swift"), encoding: .utf8), "Different")
    }
}
