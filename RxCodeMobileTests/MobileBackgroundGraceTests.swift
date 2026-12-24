import RxCodeSync
import SwiftUI
import UIKit
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileBackgroundGraceTests: XCTestCase {
    /// Stands in for UIKit's background-task bookkeeping.
    @MainActor
    private final class FakeSystem {
        var remaining: TimeInterval = 30
        var onExpiration: (@MainActor () -> Void)?
        var ended = 0

        func grace() -> MobileBackgroundGrace {
            MobileBackgroundGrace(system: .init(
                begin: { [self] in onExpiration = $0; return UIBackgroundTaskIdentifier(rawValue: 7) },
                end: { [self] _ in ended += 1 },
                remaining: { [self] in remaining }
            ), pollInterval: .milliseconds(5))
        }
    }

    private func makeApp(_ system: FakeSystem) -> MobileAppState {
        let app = MobileAppState()
        app.pairedDesktops = []
        app.clientStarted = true
        app.connectionState = .connected
        app.backgroundGrace = system.grace()
        return app
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testQuickReturnKeepsConnection() async throws {
        let system = FakeSystem()
        let app = makeApp(system)
        app.handleScenePhase(.background)
        app.handleScenePhase(.background)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(app.backgroundGrace.isHolding)
        XCTAssertFalse(app.relaySuspendedForBackground)
        XCTAssertFalse(app.isResumingFromBackground)

        app.handleScenePhase(.active)
        system.remaining = 0
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(app.relaySuspendedForBackground)
        XCTAssertNil(app.lifecycleTask)
        XCTAssertEqual(system.ended, 1)
    }

    func testConnectionClosesBeforeBackgroundTimeRunsOut() async throws {
        let system = FakeSystem()
        let app = makeApp(system)
        app.handleScenePhase(.background)
        system.remaining = MobileBackgroundGrace.shutdownMargin
        try await waitUntil { system.ended == 1 }
        XCTAssertTrue(app.relaySuspendedForBackground)
        XCTAssertFalse(app.backgroundGrace.isHolding)

        // A late expiration must not suspend or end the task again.
        system.onExpiration?()
        XCTAssertEqual(system.ended, 1)
    }

    func testExpirationSuspendsAndEndsTaskImmediately() async {
        let system = FakeSystem()
        let app = makeApp(system)
        app.handleScenePhase(.background)
        system.onExpiration?()
        XCTAssertTrue(app.relaySuspendedForBackground)
        XCTAssertEqual(system.ended, 1)
        await app.lifecycleTask?.value
    }

    func testDeclinedBackgroundTimeSuspendsImmediately() async {
        let app = makeApp(FakeSystem())
        app.backgroundGrace = MobileBackgroundGrace(system: .init(begin: { _ in nil }, end: { _ in }, remaining: { 30 }))
        app.handleScenePhase(.background)
        XCTAssertTrue(app.relaySuspendedForBackground)
        await app.lifecycleTask?.value
    }
}
