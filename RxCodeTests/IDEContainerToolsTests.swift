import RxCodeCore
import XCTest
@testable import RxCode

nonisolated final class IDEContainerToolsTests: XCTestCase {
    private let config = "dev team\0dev team\0staging\0"
    private let deployments = #"{"items":[{"metadata":{"name":"api","uid":"u1","namespace":"web","annotations":{"token":"private"}},"spec":{"replicas":2},"status":{"readyReplicas":1}}]}"#
    private let scale: JSONValue = ["context": "dev team", "namespace": "web", "kind": "deployments",
                                     "name": "api", "uid": "u1", "action": "scale", "replicas": 0]
    private let repository = #"[{"name":"demo","url":"https://user:private@registry.test/"}]"#
    private let chart = #"[{"name":"demo/sample","version":"1.0.2","description":"private"}]"#
    private let install: JSONValue = ["context": "dev team", "namespace": "web", "release": "sample",
                                      "chart": "demo/sample", "version": "1.0.2"]

    @MainActor
    func testKubernetesReadsDoNotExposeRawInput() async throws {
        let runner = Runner([config, config, deployments])
        let tools = IDEContainerTools(kube: Kubectl(run: { try await runner.run($0) }))
        let contexts = try await tools.call(.contexts, arguments: [:], confirm: unexpected)
        XCTAssertEqual(contexts["current"], "dev team")
        let list = try await tools.call(.resources, arguments: [
            "context": "dev team", "namespace": "web", "kind": "deployments"
        ], confirm: unexpected)
        XCTAssertEqual(list["items"]?[0]?["uid"], "u1")
        XCTAssertEqual(list["items"]?[0]?["replicas"], 2)
        XCTAssertEqual(list["items"]?[0]?["health"], "warning")
        XCTAssertFalse(list.rawJSONString.contains("private"))
    }

    @MainActor
    func testClusterMetricsUseCurrentReadings() async throws {
        let runner = Runner([config, "node1 500m 10% 4Mi 10%\nnode2 1000m 20% 8Mi 20%"])
        let tools = IDEContainerTools(kube: Kubectl(run: { try await runner.run($0) }))
        let result = try await tools.call(.metrics, arguments: ["context": "dev team"], confirm: unexpected)
        XCTAssertEqual(result["cpu_cores"], 1.5)
        XCTAssertEqual(result["memory_bytes"], 12582912)
        let calls = await runner.calls
        XCTAssertEqual(calls.last, ["top", "nodes", "--no-headers", "--context=dev team", "--request-timeout=15s"])
    }

    @MainActor
    func testMutationRequiresConfirmationAndScopedFreshTarget() async throws {
        for approved in [false, true] {
            let runner = Runner([config, deployments, config, "u1", ""])
            let tools = IDEContainerTools(kube: Kubectl(run: { try await runner.run($0) }))
            let output = try await tools.call(.workload, arguments: scale) { request in
                XCTAssertTrue(request.isDestructive)
                XCTAssertTrue(request.message?.contains("dev team") == true)
                XCTAssertTrue(request.message?.contains("2 → 0") == true)
                return approved
            }
            let calls = await runner.calls
            XCTAssertEqual(output["status"], approved ? "submitted" : "cancelled")
            XCTAssertEqual(calls.count, approved ? 5 : 2)
            if approved {
                XCTAssertEqual(calls.last, ["scale", "deployments/api", "--replicas=0", "--current-replicas=2",
                                            "--context=dev team", "--request-timeout=15s", "--namespace=web"])
            }
        }
    }

    @MainActor
    func testMalformedOrStaleTargetsNeverReachConfirmation() async throws {
        let runner = Runner([config, deployments])
        let tools = IDEContainerTools(kube: Kubectl(run: { try await runner.run($0) }))
        for (tool, arguments): (IDEContainerTool, JSONValue) in [
            (.inventory, ["runtime": "apple", "resource": "volumes", "context": "dev"]),
            (.inventory, ["runtime": "docker", "resource": "containers"]),
            (.container, ["runtime": "apple", "action": "exec", "target": "web"]),
            (.container, ["runtime": "apple", "action": "pull", "target": "localhost:8080/private"]),
            (.contexts, ["raw": true]),
            (.resources, ["context": "dev team", "kind": "secrets"]),
            (.resources, ["context": "dev team", "kind": "deployments", "name": .string(String(repeating: "a", count: 513))]),
            (.workload, ["context": "dev team", "kind": "deployments", "name": "api", "action": "delete"]),
            (.workload, ["context": "dev team", "namespace": "web", "kind": "deployments", "name": "api",
                         "uid": "stale", "action": "delete"])
        ] {
            do {
                _ = try await tools.call(tool, arguments: arguments, confirm: unexpected)
                XCTFail("Accepted invalid target")
            } catch IDEToolError.invalidArguments { }
        }
        let calls = await runner.calls
        XCTAssertEqual(calls.map(\.first), ["config", "get"])
    }

    @MainActor
    func testHelmMetadataAndPinnedInstall() async throws {
        let kubectl = Runner([config])
        let helm = Runner([repository, "NAME VERSION DESCRIPTION\nmonitor 1.2.3 private",
                           chart, repository, repository, chart, "private"])
        let tools = IDEContainerTools(kube: Kubectl(run: { try await kubectl.run($0) }), helm: Helm(run: { try await helm.run($0) }, currentContext: { "dev team" }))
        let repos = try await tools.call(.helmList, arguments: ["resource": "repositories"], confirm: unexpected)
        XCTAssertEqual(repos["items"], [["name": "demo"]])
        let plugins = try await tools.call(.helmList, arguments: ["resource": "plugins"], confirm: unexpected)
        XCTAssertEqual(plugins["items"], [["name": "monitor", "version": "1.2.3"]])
        let result = try await tools.call(.helmInstall, arguments: install) { request in
            XCTAssertTrue(request.message?.contains("demo/sample 1.0.2") == true)
            XCTAssertFalse(request.message?.contains("private") == true)
            return true
        }
        XCTAssertFalse(result.rawJSONString.contains("private"))
        let calls = await helm.calls
        XCTAssertEqual(calls.last, ["install", "sample", "demo/sample", "--version=1.0.2", "--kube-context=dev team", "--namespace=web"])
    }

    @MainActor
    func testChangedHelmRepositoryOrVersionInvalidatesApproval() async throws {
        for refresh in [[repository.replacingOccurrences(of: "registry.test", with: "other.test")],
                        [repository, chart.replacingOccurrences(of: "1.0.2", with: "1.0.3")]] {
            let kubectl = Runner([config])
            let helm = Runner([chart, repository] + refresh)
            let tools = IDEContainerTools(kube: Kubectl(run: { try await kubectl.run($0) }),
                                          helm: Helm(run: { try await helm.run($0) }, currentContext: { "dev team" }))
            do {
                _ = try await tools.call(.helmInstall, arguments: install) { _ in true }
                XCTFail("An outdated approval was accepted")
            } catch IDEToolError.handlerFailed { }
            let calls = await helm.calls
            // A version missing from the latest index is looked up in the full version list.
            XCTAssertEqual(calls.count, 2 + refresh.count + (refresh.count == 2 ? 1 : 0))
            XCTAssertFalse(calls.contains { $0.first == "install" })
        }
    }

    @MainActor
    func testContainerInventoryRedactsMountsAndHonorsDecisions() async throws {
        let runtime = Lifecycle()
        let tools = IDEContainerTools(lifecycle: runtime)
        let rows = try await tools.call(.inventory, arguments: ["runtime": "apple", "resource": "containers"], confirm: unexpected)
        XCTAssertEqual(rows["items"]?[0]?["id"], "api")
        XCTAssertFalse(rows.rawJSONString.contains("private"))
        let action: JSONValue = ["runtime": "apple", "action": "delete", "target": "api"]
        let cancelled = try await tools.call(.container, arguments: action) { _ in false }
        XCTAssertEqual(cancelled["status"], "cancelled")
        let approved = try await tools.call(.container, arguments: action) { request in
            XCTAssertTrue(request.isDestructive)
            XCTAssertTrue(request.message?.contains("api") == true)
            return true
        }
        XCTAssertEqual(approved["status"], "completed")
        let performed = await runtime.performed
        XCTAssertEqual(performed, ["Delete Container"])
    }

    @MainActor
    func testDockerInventoryProjectsOnlyNamedFieldsAndPinsContext() async throws {
        let runner = Runner(["dev", "dev\nprod", #"{"id":"abc","name":"api","state":"running","image":"nginx","ports":"","command":"private"}"#])
        let tools = IDEContainerTools(docker: DockerCLI(run: { try await runner.run($0) }))
        let output = try await tools.call(.inventory, arguments: [
            "runtime": "docker", "context": "prod", "resource": "containers"
        ], confirm: unexpected)
        XCTAssertEqual(output["items"]?[0]?["name"], "api")
        XCTAssertFalse(output.rawJSONString.contains("private"))
        let calls = await runner.calls
        XCTAssertEqual(calls.last?.first, "--context=prod")
        XCTAssertFalse(calls.last?.last?.contains("Command") == true)
    }

    @MainActor
    func testDockerActionRequiresSameDaemonAndFullIDAfterApproval() async throws {
        let id = String(repeating: "a", count: 64)
        let row = #"{"id":"\#(id)","name":"api","state":"exited","image":"nginx","ports":""}"#
        for changed in [true, false] {
            let runner = Runner(["dev", "dev", "daemon1", row, "dev", "dev", changed ? "daemon2" : "daemon1", row, ""])
            let tools = IDEContainerTools(docker: DockerCLI(run: { try await runner.run($0) }))
            do {
                let output = try await tools.call(.container, arguments: [
                    "runtime": "docker", "context": "dev", "action": "delete", "target": .string(id)
                ]) { request in
                    XCTAssertTrue(request.isDestructive)
                    XCTAssertTrue(request.message?.contains(id) == true)
                    return true
                }
                XCTAssertFalse(changed)
                XCTAssertEqual(output["status"], "completed")
            } catch IDEToolError.handlerFailed {
                XCTAssertTrue(changed)
            }
            let calls = await runner.calls
            let deletes = calls.filter { $0.contains("rm") }
            XCTAssertEqual(deletes, changed ? [] : [["--context=dev", "container", "rm", id]])
        }
    }

    @MainActor
    private func unexpected(_ request: ConfirmationTool.Request) async throws -> Bool {
        XCTFail("Unexpected confirmation")
        return false
    }

    private actor Runner {
        var replies: [String]
        private(set) var calls: [[String]] = []
        init(_ replies: [String]) { self.replies = replies }
        func run(_ args: [String]) throws -> String {
            calls.append(args)
            guard !replies.isEmpty else { throw URLError(.badServerResponse) }
            return replies.removeFirst()
        }
    }

    private actor Lifecycle: ContainerLifecycle {
        private(set) var performed: [String] = []
        func inventory() -> ContainerInventory {
            let mount = ContainerMount(kind: "Bind mount", source: "/private/path", destination: "/data", readOnly: true)
            return .init(containers: [.init(id: "api", state: "stopped", reference: ContainerImageReference("nginx")!,
                                            digest: "abc", mounts: [mount], mappings: [], routes: nil)])
        }
        func samples() -> [ContainerSample] { [] }
        func perform(_ action: ContainerAction) { performed.append(action.title) }
    }

    @MainActor
    func testBypassStillRequiresConfirmationForTheSameTurn() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let session = UUID().uuidString
        let runtime = Lifecycle()
        let tools = IDEContainerTools(lifecycle: runtime)
        app.updateState(session) {
            $0.permissionMode = .bypassPermissions
            $0.isStreaming = true
            $0.activeStreamId = UUID()
        }
        let pending = Task {
            try await app.handleContainerTool(.container, arguments: [
                "runtime": "apple", "action": "delete", "target": "api"
            ], sessionKey: session, tools: tools)
        }
        defer { pending.cancel() }
        for _ in 0..<100 where app.agentConfirmations(forSession: session).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let prompt = try XCTUnwrap(app.agentConfirmations(forSession: session).first)
        XCTAssertTrue(prompt.request.isDestructive)
        app.updateState(session) { $0.activeStreamId = UUID() }
        app.settleAgentConfirmation(id: prompt.id, confirmed: true)
        do {
            _ = try await pending.value
            XCTFail("An approval from the previous turn was accepted")
        } catch is CancellationError { }
        let performed = await runtime.performed
        XCTAssertTrue(performed.isEmpty)
        XCTAssertTrue(app.agentConfirmations(forSession: session).isEmpty)
    }

    @MainActor
    func testDesktopAndLocalDiscoveryAndTurnRestrictions() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let session = UUID().uuidString
        app.updateState(session) {
            $0.agentProvider = .codex
            $0.permissionMode = .bypassPermissions
        }
        let desktop = await app.ideAvailableTools(forSession: session)
        let local = await app.inProcessAgentTools(sessionKey: session, role: .direct)
        let coordinator = await app.inProcessAgentTools(sessionKey: session, role: .mainAgent)
        for tool in IDEContainerTool.allCases {
            XCTAssertEqual(desktop.filter { $0.name == tool.rawValue }.count, 1)
            XCTAssertEqual(local.tools.filter { $0.name == tool.rawValue }.count, 1)
            XCTAssertEqual(coordinator.tools.contains { $0.name == tool.rawValue }, tool.readOnly)
        }

        // Bad arguments keep this test independent of installed CLIs. A disabled
        // turn must be rejected before the tool even validates the arguments.
        for tool in IDEContainerTool.allCases where !tool.readOnly {
            do {
                _ = try await app.ideHandleToolCall(name: tool.rawValue, arguments: [:], sessionKey: session)
                XCTFail("Accepted a change outside a turn")
            } catch IDEToolError.notSupported { }
        }
        app.updateState(session) {
            $0.isStreaming = true
            $0.activeStreamId = UUID()
            $0.planMode = true
        }
        for tool in IDEContainerTool.allCases {
            do {
                _ = try await local.call(tool.rawValue, ["unexpected": true])
                XCTFail("Accepted an invalid request")
            } catch IDEToolError.notSupported {
                XCTAssertFalse(tool.readOnly)
            } catch IDEToolError.invalidArguments {
                XCTAssertTrue(tool.readOnly)
            }
        }
        XCTAssertTrue(app.agentConfirmations(forSession: session).isEmpty)
    }
}
