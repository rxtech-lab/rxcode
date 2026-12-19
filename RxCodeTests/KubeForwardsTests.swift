import XCTest
@testable import RxCode

@MainActor
final class KubeForwardsTests: XCTestCase {
    func testForwardIsPinnedToContextNamespaceTargetAndLoopback() throws {
        for (kind, path) in [(KubeKind.pods, "pod/api"), (.services, "service/api")] {
            let route = try KubeForward(context: "dev team", item: item(kind), local: 8080, remote: 80)
            XCTAssertEqual(route.address, "127.0.0.1:8080")
            XCTAssertEqual(route.arguments, [
                "port-forward", path, "8080:80", "--address=127.0.0.1", "--context=dev team",
                "--namespace=web", "--pod-running-timeout=30s"
            ])
        }
    }

    func testInvalidPortsAndTargetsAreRejected() {
        for port in [-1, 0, 65536] {
            XCTAssertThrowsError(try KubeForward(context: "dev", item: item(.pods), local: port, remote: 80))
            XCTAssertThrowsError(try KubeForward(context: "dev", item: item(.pods), local: 8080, remote: port))
        }
        let targets = [item(.deployments), item(.pods, namespace: nil), item(.services, name: "--help"),
                       item(.services, namespace: "foo/bar"), item(.pods, status: "Terminating")]
        for target in targets {
            XCTAssertThrowsError(try KubeForward(context: "dev", item: target, local: 8080, remote: 80))
        }
        XCTAssertThrowsError(try KubeForward(context: "", item: item(.pods), local: 8080, remote: 80))
    }

    func testReadyDuplicatePortAndStopAllCancelSessions() async throws {
        let started = expectation(description: "Both sessions listening")
        let stopped = expectation(description: "Both sessions cancelled")
        started.expectedFulfillmentCount = 2
        stopped.expectedFulfillmentCount = 2
        let forwards = KubeForwards { _, ready in
            await ready()
            started.fulfill()
            defer { stopped.fulfill() }
            try await Task.sleep(for: .seconds(30))
        }
        let first = try KubeForward(context: "dev", item: item(.pods), local: 8080, remote: 80)
        let second = try KubeForward(context: "dev", item: item(.services), local: 8081, remote: 80)
        try forwards.start(first)
        XCTAssertFalse(try XCTUnwrap(forwards.routes.first).ready)
        XCTAssertThrowsError(try forwards.start(first))
        try forwards.start(second)
        await fulfillment(of: [started], timeout: 3)
        XCTAssertTrue(forwards.routes.allSatisfy(\.ready))
        forwards.stop(first.id)
        XCTAssertEqual(forwards.routes.map(\.id), [second.id])
        forwards.stopAll()
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertTrue(forwards.routes.isEmpty)
        XCTAssertNil(forwards.error)
    }

    private func item(_ kind: KubeKind, namespace: String? = "web", name: String = "api",
                      status: String = "Running") -> KubeResource {
        KubeResource(id: "uid", kind: kind, name: name, namespace: namespace, status: status, health: .healthy,
                     detail: "", ready: nil, restarts: nil, replicas: nil, containers: [], createdAt: nil)
    }
}
