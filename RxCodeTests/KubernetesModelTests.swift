import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class KubernetesModelTests: XCTestCase {
    func testDeploymentInspectorKeepsSidebarAndTableAnchored() async throws {
        let model = KubernetesModel(client: BrowserClient())
        await model.refreshContexts()
        model.page = .resources(.deployments)
        await model.load(model.query)
        let deployment = try XCTUnwrap(model.resources[.deployments]?.first)
        let host = NSHostingController(rootView: KubernetesWindow().environment(model))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.orderBack(nil)
        defer { window.close() }

        func tables(in view: NSView) -> [NSTableView] {
            if let table = view as? NSTableView { return [table] }
            return view.subviews.flatMap { tables(in: $0) }
        }
        func frame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: nil) }

        host.view.layoutSubtreeIfNeeded()
        let views = tables(in: host.view)
        let sidebar = try XCTUnwrap(views.first { $0.numberOfColumns == 1 })
        let table = try XCTUnwrap(views.first { $0.numberOfColumns > 1 })
        let viewport = try XCTUnwrap(table.enclosingScrollView)
        let sidebarFrame = frame(sidebar)
        let tableStart = frame(table).minX
        let originalEnd = frame(viewport).maxX

        // The old inspector shifted the entire split view only during presentation.
        model.inspection = .init(deployment)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertEqual(frame(sidebar).minX, sidebarFrame.minX, accuracy: 1)
            XCTAssertEqual(frame(sidebar).width, sidebarFrame.width, accuracy: 1)
            XCTAssertEqual(frame(table).minX, tableStart, accuracy: 1)
        }
        XCTAssertEqual(originalEnd - frame(viewport).maxX, 410, accuracy: 1)
        model.inspection = nil
        host.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(frame(viewport).maxX, originalEnd, accuracy: 1)
    }

    func testSwitchClearsClusterStateAndPreservesSelectedPage() async throws {
        let model = KubernetesModel(client: BrowserClient())
        await model.refreshContexts()
        model.page = .resources(.pods)
        model.namespace = "web"
        await model.load(model.query)
        model.inspection = .init(try XCTUnwrap(model.resources[.pods]?.first))
        model.expanded = true
        XCTAssertNotNil(model.resources[.namespaces])

        await model.switchContext(to: "staging")

        XCTAssertEqual(model.context, "staging")
        XCTAssertEqual(model.page, .resources(.pods))
        XCTAssertNil(model.namespace)
        XCTAssertNil(model.inspection)
        XCTAssertFalse(model.expanded)
        XCTAssertTrue(model.resources.isEmpty)
        XCTAssertNil(model.updatedAt)
        XCTAssertNil(model.switchError)
        XCTAssertFalse(model.busy)
    }

    func testFailedSwitchAndUnchangedReadbackKeepExistingContext() async {
        let model = KubernetesModel(client: BrowserClient())
        await model.refreshContexts()
        model.namespace = "web"
        await model.load(model.query)
        let original = model.resources

        for context in ["locked", "unchanged"] {
            await model.switchContext(to: context)
            XCTAssertEqual(model.context, "dev")
            XCTAssertEqual(model.namespace, "web")
            XCTAssertEqual(model.resources, original)
            XCTAssertNotNil(model.switchError)
            XCTAssertFalse(model.busy)
        }
        await model.switchContext(to: "staging")
        XCTAssertNil(model.switchError)
    }

    func testRefreshClearsSwitchErrorAndReadbackWinsAfterWriteFailure() async {
        let model = KubernetesModel(client: BrowserClient())
        await model.refreshContexts()
        await model.switchContext(to: "locked")
        XCTAssertEqual(model.switchError, "Forbidden")
        await model.refreshContexts()
        XCTAssertEqual(model.context, "dev")
        XCTAssertNil(model.switchError)

        await model.switchContext(to: "late")
        XCTAssertEqual(model.context, "late")
        XCTAssertNil(model.switchError)
    }

    func testLateResultCannotReplaceNewClusterResources() async {
        let started = expectation(description: "Listing dev pods")
        let release = AsyncStream<Void>.makeStream()
        let client = BrowserClient {
            started.fulfill()
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        model.page = .resources(.pods)
        let oldQuery = model.query
        let oldLoad = Task { await model.load(oldQuery) }
        await fulfillment(of: [started], timeout: 3)
        await model.switchContext(to: "staging")
        if model.context == "staging" { await model.load(model.query) }
        release.continuation.finish()
        await oldLoad.value

        XCTAssertEqual(model.context, "staging")
        XCTAssertEqual(model.resources[.pods]?.map(\.name), ["staging-pods"])
        XCTAssertFalse(model.loading)
    }

    func testLateFailureCannotReplaceNewerResultsForSameQuery() async {
        let started = expectation(description: "First pod request started")
        let release = AsyncStream<Void>.makeStream()
        let client = BrowserClient {
            started.fulfill()
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
            throw CocoaError(.fileReadUnknown)
        }
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        model.page = .resources(.pods)
        let query = model.query
        let oldLoad = Task { await model.load(query) }
        await fulfillment(of: [started], timeout: 3)
        await model.load(query)
        release.continuation.finish()
        await oldLoad.value

        XCTAssertNil(model.failures[.pods])
        XCTAssertEqual(model.resources[.pods]?.map(\.name), ["dev-pods"])
        XCTAssertFalse(model.loading)
    }

    func testOverviewRetainsAccessibleResourcesAndRefreshRetriesFailedKinds() async {
        let client = BrowserClient()
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        model.namespace = "web"
        let original = model.query
        await model.load(original)
        XCTAssertEqual(model.failures[.nodes], "Forbidden")
        XCTAssertNil(model.resources[.nodes])
        XCTAssertEqual(model.resources[.pods]?.first?.namespace, "web")
        XCTAssertNotNil(model.resources[.services])
        XCTAssertNotNil(model.updatedAt)

        await client.allowNodes()
        await model.refresh()
        XCTAssertNotEqual(model.query, original)
        await model.load(model.query)
        XCTAssertTrue(model.failures.isEmpty)
        XCTAssertEqual(model.resources[.nodes]?.count, 1)
        XCTAssertNil(model.resources[.nodes]?.first?.namespace)
    }

    func testNodeOpenedFromClusterInspectorRefreshesOnAPodsPage() async throws {
        let client = BrowserClient()
        await client.allowNodes()
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        model.inspection = .cluster
        XCTAssertNil(model.nodeInspectionQuery, "Overview already loads nodes.")

        model.page = .resources(.pods)
        await model.load(model.query)
        model.inspection = .cluster
        let original = try XCTUnwrap(model.nodeInspectionQuery)
        await model.loadClusterNodes(original)
        let node = try XCTUnwrap(model.resources[.nodes]?.first)
        model.inspection = .init(node)
        XCTAssertEqual(model.inspectedResource, node)

        await client.allowNodes(false)
        await model.refresh()
        let refreshed = try XCTUnwrap(model.nodeInspectionQuery)
        XCTAssertNotEqual(original, refreshed)
        await model.loadClusterNodes(refreshed)
        XCTAssertNil(model.inspectedResource)
        XCTAssertEqual(model.failures[.nodes], "Forbidden")

        await client.allowNodes()
        await model.refresh()
        await model.loadClusterNodes(try XCTUnwrap(model.nodeInspectionQuery))
        XCTAssertEqual(model.inspectedResource, node)
        model.inspection = nil
        XCTAssertNil(model.nodeInspectionQuery)
    }

    func testExternalContextChangeInvalidatesPendingConfirmation() async throws {
        let client = BrowserClient()
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        await model.load(model.query)
        let pod = try XCTUnwrap(model.resources[.pods]?.first)
        model.prepare(.delete, for: pod)
        let target = try XCTUnwrap(model.operation)

        await model.switchContext(to: "staging")
        XCTAssertEqual(model.context, "dev", "An open confirmation must block in-app switching.")
        try await client.useContext("staging")
        await model.refresh()
        XCTAssertEqual(model.context, "staging")
        XCTAssertNil(model.operation)
        await model.perform(target, action: .delete)
        model.prepare(.delete, for: pod)
        XCTAssertNil(model.operation)
        let actions = await client.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testScaleUsesConfirmedCountOnceAndSchedulesReload() async throws {
        let client = BrowserClient()
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        let query = model.query
        await model.load(query)
        let deployment = try XCTUnwrap(model.resources[.deployments]?.first)
        model.inspection = .init(deployment)
        model.prepare(.scale(1), for: deployment)
        let target = try XCTUnwrap(model.operation)
        await model.perform(target, action: .scale(3))
        await model.perform(target, action: .scale(3))

        let actions = await client.actions
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.action, .scale(3))
        XCTAssertEqual(actions.first?.resource, deployment)
        XCTAssertEqual(actions.first?.context, "dev")
        XCTAssertNil(model.inspection)
        XCTAssertFalse(model.expanded)
        XCTAssertNil(model.operation)
        XCTAssertFalse(model.busy)
        XCTAssertNotNil(model.notice)
        XCTAssertNotEqual(query, model.query)
    }

    func testScaleConfirmationRejectsOtherActionsAndInvalidCounts() async throws {
        let client = BrowserClient()
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        await model.load(model.query)
        let deployment = try XCTUnwrap(model.resources[.deployments]?.first)
        model.prepare(.delete, for: try XCTUnwrap(model.resources[.services]?.first))
        XCTAssertNil(model.operation)
        model.prepare(.scale(2), for: deployment)
        XCTAssertNil(model.operation)

        for action in [KubeAction.restart, .delete, .scale(-1), .scale(1), .scale(Int.max)] {
            model.prepare(.scale(1), for: deployment)
            let target = try XCTUnwrap(model.operation)
            await model.perform(target, action: action)
            XCTAssertNil(model.operation)
            XCTAssertNotNil(model.actionError)
        }
        let actions = await client.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testChangedReplicaCountInvalidatesConfirmationAndStaleSelection() async throws {
        let client = BrowserClient()
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        await model.load(model.query)
        let deployment = try XCTUnwrap(model.resources[.deployments]?.first)
        model.prepare(.scale(1), for: deployment)
        let target = try XCTUnwrap(model.operation)

        await client.setReplicas(2)
        await model.load(model.query)
        await model.perform(target, action: .scale(0))
        XCTAssertNotNil(model.actionError)
        model.prepare(.scale(1), for: deployment)
        XCTAssertNil(model.operation)
        let actions = await client.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testDeleteDeploymentRequiresConfirmedSelection() async throws {
        let client = BrowserClient()
        let model = KubernetesModel(client: client)
        await model.refreshContexts()
        model.page = .resources(.deployments)
        await model.load(model.query)
        let deployment = try XCTUnwrap(model.resources[.deployments]?.first)
        model.inspection = .init(deployment)
        model.prepare(.delete, for: deployment)
        let target = try XCTUnwrap(model.operation)
        await model.perform(target, action: .delete)
        await model.perform(target, action: .delete)
        let actions = await client.actions
        XCTAssertEqual(actions.map(\.action), [.delete])
        XCTAssertEqual(actions.first?.resource, deployment)
        XCTAssertNil(model.inspection)
    }

    func testRejectedRestartLeavesDetailsOpenAndReportsFailure() async throws {
        let model = KubernetesModel(client: BrowserClient())
        await model.refreshContexts()
        await model.load(model.query)
        let deployment = try XCTUnwrap(model.resources[.deployments]?.first)
        model.inspection = .init(deployment)
        model.prepare(.restart, for: deployment)
        let target = try XCTUnwrap(model.operation)
        await model.perform(target, action: .restart)

        XCTAssertEqual(model.actionError, "Forbidden")
        XCTAssertNil(model.notice)
        XCTAssertNil(model.operation)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.inspectedResource, deployment)
    }
}

private actor BrowserClient: KubernetesClient {
    private struct Forbidden: LocalizedError {
        var errorDescription: String? { "Forbidden" }
    }

    private var current = "dev"
    private var canListNodes = false
    private var replicas = 1
    private var beforeDevPods: (@Sendable () async throws -> Void)?
    private(set) var actions: [(action: KubeAction, resource: KubeResource, context: String)] = []

    init(beforeDevPods: (@Sendable () async throws -> Void)? = nil) {
        self.beforeDevPods = beforeDevPods
    }

    func config() -> KubeConfig {
        KubeConfig(contexts: ["dev", "staging", "locked", "unchanged", "late"], current: current)
    }

    func useContext(_ name: String) throws {
        if name == "locked" { throw Forbidden() }
        if name != "unchanged" { current = name }
        if name == "late" { throw CocoaError(.fileWriteUnknown) }
    }

    func allowNodes(_ allowed: Bool = true) { canListNodes = allowed }
    func setReplicas(_ count: Int) { replicas = count }

    func list(_ kind: KubeKind, context: String, namespace: String?) async throws -> [KubeResource] {
        if kind == .nodes && !canListNodes { throw Forbidden() }
        if kind == .pods, context == "dev", let beforeDevPods {
            self.beforeDevPods = nil
            try await beforeDevPods()
        }
        let name = "\(context)-\(kind.rawValue)"
        return [KubeResource(
            id: name, kind: kind, name: name, namespace: namespace ?? (kind.isNamespaced ? "default" : nil),
            status: "Ready", health: .healthy, detail: "", ready: nil, restarts: nil,
            replicas: kind == .deployments ? replicas : nil, containers: [], createdAt: nil
        )]
    }

    func describe(_ resource: KubeResource, context: String) -> String { "" }
    func logs(_ resource: KubeResource, context: String, container: String?) -> String { "" }

    func perform(_ action: KubeAction, on resource: KubeResource, context: String) throws {
        actions.append((action, resource, context))
        if action == .restart { throw Forbidden() }
    }
}
