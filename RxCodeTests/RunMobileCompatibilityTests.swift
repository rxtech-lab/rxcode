import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

@MainActor
final class RunMobileCompatibilityTests: XCTestCase {
    func testLegacyStartUsesPrimaryCheckoutAndPreservesRoutingOnEdit() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.runService.onTasksChanged = nil
        let project = Project(name: "Shop", path: FileManager.default.temporaryDirectory.path)
        state.projects = [project]
        let profile = RunProfile(projectId: project.id, name: "Web", bash: .init(command: "true"),
                                 routing: .init(mode: .disabled, preferredPort: 41012))
        state.runProfilesByProject[project.id] = [profile]
        defer {
            state.mobileSnapshotBroadcastTask?.cancel()
            state.runService.stopAll()
        }

        var edited = profile
        edited.name = "Frontend"
        edited.routing = .init()
        await state.handleMobileRunProfileMutation(
            .init(projectID: project.id, operation: .upsert, profile: edited), fromHex: "unpaired-test"
        )
        let legacy = """
        {"clientRequestID":"\(UUID())","projectID":"\(project.id)","profileID":"\(profile.id)"}
        """
        let request = try JSONDecoder().decode(RunProfileRunRequestPayload.self, from: Data(legacy.utf8))
        await state.handleMobileRunProfileRun(request, fromHex: "unpaired-test")
        let task = try XCTUnwrap(state.runService.tasks.first)
        XCTAssertEqual(task.profile.name, edited.name)
        XCTAssertEqual(task.profile.routing, profile.routing)
        XCTAssertNil(task.context.key.linkedRoot)
        XCTAssertEqual(task.context.checkoutRoot, RunInstanceKey.canonical(project.path))
        await state.runService.shutdown()
    }

    func testAmbiguousStopLeavesBothRunningAndExplicitIDNeverFallsBack() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let service = state.runService
        service.onTasksChanged = nil
        let project = Project(name: "Shop", path: FileManager.default.temporaryDirectory.path)
        let profile = RunProfile(projectId: project.id, name: "Web")
        // Both starts are synchronous. Stop before yielding to their launch workers.
        let main = service.start(profile: profile, project: project)
        let cart = service.start(profile: profile, project: project, checkout: project.path + "/cart")
        defer { service.stopAll() }
        let snapshots = state.mobileRunTaskSnapshots()
        XCTAssertEqual(Set(snapshots.map(\.profileName)), ["Web · main", "Web · cart"])
        XCTAssertTrue(snapshots.allSatisfy(\.isRunning))
        XCTAssertEqual(snapshots.first(where: { $0.taskId == cart.id })?.resolvedCwd, cart.resolvedCwd)
        XCTAssertNotEqual(cart.resolvedCwd, main.resolvedCwd)

        let ambiguous = service.stopMobileRequest(taskID: nil, projectID: project.id, profileID: profile.id)
        XCTAssertNil(ambiguous.0)
        XCTAssertTrue(try XCTUnwrap(ambiguous.1).contains("multiple checkouts"))
        XCTAssertEqual(Set(service.activeTasks.map(\.id)), [main.id, cart.id])

        let explicit = service.stopMobileRequest(taskID: cart.id, projectID: nil, profileID: nil)
        XCTAssertEqual(explicit.0?.id, cart.id)
        XCTAssertNil(explicit.1)
        XCTAssertEqual(cart.status, .stopped)
        let stale = service.stopMobileRequest(taskID: cart.id, projectID: project.id, profileID: profile.id)
        XCTAssertNil(stale.0)
        XCTAssertNotNil(stale.1)
        XCTAssertEqual(service.activeTasks.map(\.id), [main.id])

        let unique = service.stopMobileRequest(taskID: nil, projectID: project.id, profileID: profile.id)
        XCTAssertEqual(unique.0?.id, main.id)
        XCTAssertNil(unique.1)
        XCTAssertTrue(service.activeTasks.isEmpty)
        await service.shutdown()
    }
}
