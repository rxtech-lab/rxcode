import XCTest
@testable import RxCode

@MainActor
final class KubectlTests: XCTestCase {
    private let context = "dev team"
    private let selection = "dev team\0dev team\0-test\0"
    private let flags = ["--context=dev team", "--request-timeout=15s"]
    private let configCommand = [
        "config", "view", "-o", #"jsonpath={.current-context}{"\u0000"}{range .contexts[*]}{.name}{"\u0000"}{end}"#
    ]

    func testContextNamesPreserveSpacesAndLeadingDashes() async throws {
        let runner = Runner([selection, ""])
        let client = Kubectl(run: { await runner.run($0) })
        let config = try await client.config()
        XCTAssertEqual(config, KubeConfig(contexts: [context, "-test"], current: context))
        try await client.useContext("-test")
        let calls = await runner.calls
        XCTAssertEqual(calls, [configCommand, ["config", "use-context", "--", "-test"]])
    }

    func testNoImplicitSelectionForEmptyUnsetOrMissingContext() async throws {
        let runner = Runner(["\0", "\0dev team\0", "missing\0dev team\0", "dev team"])
        let client = Kubectl(run: { await runner.run($0) })
        for expected in [[], [context], [context]] {
            let config = try await client.config()
            XCTAssertEqual(config, KubeConfig(contexts: expected, current: nil))
        }
        await assertRejected { _ = try await client.config() }
    }

    func testListsUseExplicitContextAndOnlyScopeNamespacedKinds() async throws {
        let runner = Runner(Array(repeating: #"{"items":[]}"#, count: 3))
        let client = Kubectl(run: { await runner.run($0) })
        _ = try await client.list(.nodes, context: context, namespace: "web")
        _ = try await client.list(.pods, context: context, namespace: nil)
        _ = try await client.list(.pods, context: context, namespace: "web")
        let calls = await runner.calls
        XCTAssertEqual(calls, [
            ["get", "nodes", "-o", "json"] + flags,
            ["get", "pods", "-o", "json"] + flags + ["--all-namespaces"],
            ["get", "pods", "-o", "json"] + flags + ["--namespace=web"]
        ])
    }

    func testSecretListingRequestsMetadataOnlyAndRejectsDescribe() async throws {
        let runner = Runner(["token\0web\0uid-7\02026-12-18T10:00:00Z\0\0Secret\0"])
        let client = Kubectl(run: { await runner.run($0) })
        let items = try await client.list(.secrets, context: context, namespace: "web")
        let secret = try XCTUnwrap(items.first)
        XCTAssertEqual(secret.id, "uid-7")
        XCTAssertEqual(secret.namespace, "web")
        XCTAssertEqual(secret.status, "Created")
        XCTAssertNotNil(secret.createdAt)
        await assertRejected { _ = try await client.describe(secret, context: context) }
        let calls = await runner.calls
        XCTAssertEqual(calls.count, 1)
        let command = try XCTUnwrap(calls.first)
        XCTAssertEqual(command.prefix(3), ["get", "secrets", "-o"])
        let query = try XCTUnwrap(command.dropFirst(3).first)
        XCTAssertTrue(query.hasPrefix("jsonpath="))
        XCTAssertTrue(query.contains(".metadata.name"))
        XCTAssertFalse(query.contains(".data"))
        XCTAssertFalse(query.contains(".annotations"))
    }

    func testMetricsAggregateNodesAndOnlySelectedWorkloadPods() async throws {
        let runner = Runner([
            "node1 250m 5% 1Gi 10%\nnode2 500m 25% 256Mi 15%\n",
            "api-a 125m 512Mi\napi-b 250m 1024Ki\n",
            "node1 250m 5% 1Gi 10%\nnode2 <unknown> <unknown> <unknown> <unknown>\n"
        ])
        let client = Kubectl(run: { await runner.run($0) })
        let cluster = try await client.metrics(context: context, resource: nil)
        XCTAssertEqual(cluster.cpu, 0.75)
        XCTAssertEqual(cluster.memory, 1280 * 1048576)
        var deployment = item(.deployments)
        await assertRejected { _ = try await client.metrics(context: context, resource: deployment) }
        deployment.selector = "app=api,tier in (web,worker)"
        let workload = try await client.metrics(context: context, resource: deployment)
        XCTAssertEqual(workload.cpu, 0.375)
        XCTAssertEqual(workload.memory, 513 * 1048576)
        await assertRejected { _ = try await client.metrics(context: context, resource: nil) }
        let calls = await runner.calls
        let nodes = ["top", "nodes", "--no-headers"] + flags
        let pods = ["top", "pods", "--no-headers", "--selector=app=api,tier in (web,worker)"] + flags + ["--namespace=web"]
        XCTAssertEqual(calls, [nodes, pods, nodes])
    }

    func testDescribeAndBoundedLogsUseSelectedPodAndContainer() async throws {
        let runner = Runner(["description", "log"])
        let client = Kubectl(run: { await runner.run($0) })
        let pod = item(.pods)
        let description = try await client.describe(pod, context: context)
        let logs = try await client.logs(pod, context: context, container: "proxy")
        XCTAssertEqual(description, "description")
        XCTAssertEqual(logs, "log")
        await assertRejected { _ = try await client.logs(pod, context: context, container: "unknown") }
        let calls = await runner.calls
        XCTAssertEqual(calls, [
            ["describe", "pods/api"] + flags + ["--namespace=web"],
            ["logs", "pods/api", "--tail=200", "--limit-bytes=262144", "--container=proxy"] + flags + ["--namespace=web"]
        ])
    }

    func testMutationsRecheckContextAndUIDAndPinNamespace() async throws {
        let cases: [(KubeKind, KubeAction, [String])] = [
            (.deployments, .scale(0), ["scale", "deployments/api", "--replicas=0", "--current-replicas=3"]),
            (.statefulsets, .scale(4), ["scale", "statefulsets/api", "--replicas=4", "--current-replicas=3"]),
            (.daemonsets, .restart, ["rollout", "restart", "daemonsets/api"]),
            (.deployments, .delete, ["delete", "deployments/api", "--wait=false"]),
            (.pods, .delete, ["delete", "pods/api", "--wait=false"])
        ]
        for (kind, action, command) in cases {
            let runner = Runner([selection, "uid-1", ""])
            try await Kubectl(run: { await runner.run($0) }).perform(action, on: item(kind), context: context)
            let calls = await runner.calls
            let scope = flags + ["--namespace=web"]
            XCTAssertEqual(calls, [
                configCommand,
                ["get", "\(kind.rawValue)/api", "-o", "jsonpath={.metadata.uid}"] + scope,
                command + scope
            ])
        }
    }

    func testChangedContextOrReplacedObjectStopsBeforeMutation() async {
        for outputs in [["other\0other\0dev team\0"], [selection, "new-uid"]] {
            let runner = Runner(outputs)
            let client = Kubectl(run: { await runner.run($0) })
            await assertRejected { try await client.perform(.delete, on: item(.pods), context: context) }
            let calls = await runner.calls
            XCTAssertEqual(calls.map(\.first), Array(["config", "get"].prefix(outputs.count)))
        }
    }

    func testInvalidTargetsAndUnsupportedActionsNeverRun() async {
        let runner = Runner([])
        let client = Kubectl(run: { await runner.run($0) })
        await assertRejected { try await client.useContext("context\0suffix") }
        await assertRejected { try await client.perform(.delete, on: item(.pods, namespace: nil), context: context) }
        await assertRejected { try await client.perform(.delete, on: item(.pods), context: "") }
        await assertRejected { try await client.perform(.delete, on: item(.statefulsets), context: context) }
        await assertRejected { try await client.perform(.restart, on: item(.pods), context: context) }
        await assertRejected { try await client.perform(.scale(-1), on: item(.deployments), context: context) }
        await assertRejected { try await client.perform(.scale(Int.max), on: item(.deployments), context: context) }
        let calls = await runner.calls
        XCTAssertTrue(calls.isEmpty)
    }

    private func item(_ kind: KubeKind, namespace: String? = "web") -> KubeResource {
        KubeResource(id: "uid-1", kind: kind, name: "api", namespace: namespace, status: "Ready",
                     health: .healthy, detail: "", ready: nil, restarts: nil, replicas: 3,
                     containers: ["server", "proxy"], createdAt: nil)
    }

    private func assertRejected(file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected kubectl to reject the operation.", file: file, line: line)
        } catch {}
    }

    private actor Runner {
        private var outputs: [String]
        private(set) var calls: [[String]] = []

        init(_ outputs: [String]) { self.outputs = outputs }

        func run(_ args: [String]) -> String {
            calls.append(args)
            return outputs.isEmpty ? "" : outputs.removeFirst()
        }
    }
}
