import CryptoKit
import RxCodeSync
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileDesktopReachabilityTests: XCTestCase {
    private let desktop = DeviceIdentity(privateKey: .init())

    private func connectedWorkspace() -> MobileAppState {
        let app = MobileAppState()
        app.isPaired = true
        app.pairedDesktopPubkey = desktop.publicKeyHex
        app.connectionState = .connected
        app.hasReceivedInitialSnapshot = true
        return app
    }

    func testRelayRecoveryDoesNotWaitForThreadHistory() {
        let app = connectedWorkspace()
        app.pendingThreadMessageRequest = (UUID(), "thread")
        app.handle(.stateChanged(.reconnecting(nextAttemptInSeconds: 2)))
        XCTAssertFalse(app.isDesktopReachable)
        app.handle(.stateChanged(.connecting))
        XCTAssertFalse(app.isDesktopReachable)
        app.handle(.stateChanged(.connected))
        XCTAssertTrue(app.isLoadingThreadMessages(sessionID: "thread"))
        XCTAssertTrue(app.isDesktopReachable)
        XCTAssertTrue(app.isDesktopTaskSyncReady)
    }

    func testDirectRoutesStayReachableDuringRelayFailure() {
        let app = connectedWorkspace()
        for path in [ConnectionPathKind.directLAN, .directWAN] {
            app.handle(.pathChanged(peerHex: desktop.publicKeyHex, path: path, rttMillis: 5))
            app.handle(.stateChanged(.disconnected))
            app.handle(.deliveryFailed(toHex: desktop.publicKeyHex))
            XCTAssertTrue(app.isDesktopReachable)
            XCTAssertTrue(app.isDesktopTaskSyncReady)
        }
        app.handle(.pathChanged(peerHex: desktop.publicKeyHex, path: .relay, rttMillis: nil))
        XCTAssertFalse(app.isDesktopReachable)
    }

    func testOnlyActiveMacCanFailAndRestoreRelayDelivery() {
        let app = connectedWorkspace()
        let other = DeviceIdentity(privateKey: .init())
        func receiveQueue(from peer: DeviceIdentity) {
            app.handle(.inbound(.init(from: peer.publicKey, fromHex: peer.publicKeyHex,
                                      payload: .confirmationQueue(.init(confirmations: [])))))
        }

        app.handle(.deliveryFailed(toHex: other.publicKeyHex))
        XCTAssertTrue(app.isDesktopReachable)
        app.handle(.deliveryFailed(toHex: desktop.publicKeyHex))
        XCTAssertFalse(app.isDesktopReachable)
        receiveQueue(from: other)
        XCTAssertFalse(app.isDesktopReachable)
        receiveQueue(from: desktop)
        XCTAssertTrue(app.isDesktopReachable)
    }

    func testReachabilityDoesNotSkipInitialOrResumeSnapshot() {
        let app = connectedWorkspace()
        app.hasReceivedInitialSnapshot = false
        XCTAssertTrue(app.isDesktopReachable)
        XCTAssertFalse(app.isDesktopTaskSyncReady)
        app.hasReceivedInitialSnapshot = true
        app.isResumingFromBackground = true
        XCTAssertTrue(app.isDesktopReachable)
        XCTAssertFalse(app.isDesktopTaskSyncReady)
    }
}
