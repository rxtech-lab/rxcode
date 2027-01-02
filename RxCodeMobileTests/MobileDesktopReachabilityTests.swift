import CryptoKit
import RxCodeSync
import RxCodeCore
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

    func testHistoryReplyDoesNotReplaceWorkspaceOrAdvanceWorkspaceSequence() {
        let app = connectedWorkspace()
        app.lastAppliedSnapshotSeq = 5
        app.briefingRevision = "workspace"
        app.pendingThreadMessageRequest = (UUID(), "thread")
        func receive(_ seq: UInt64, hasMore: Bool) {
            let history = SnapshotPayload(projects: [], sessions: [], activeSessionID: "thread",
                                          activeSessionMessages: [], activeSessionHasMore: hasMore,
                                          seq: seq, historyOnly: true)
            app.handle(.inbound(.init(from: desktop.publicKey, fromHex: desktop.publicKeyHex,
                                      payload: .snapshot(history))))
        }
        receive(8, hasMore: true)
        receive(7, hasMore: false)
        XCTAssertNil(app.pendingThreadMessageRequest)
        XCTAssertEqual(app.lastAppliedSnapshotSeq, 5)
        XCTAssertEqual(app.briefingRevision, "workspace")
        XCTAssertEqual(app.lastHistorySequence["thread"], 8)
        XCTAssertTrue(app.sessionsWithMoreMessages.contains("thread"))
    }

    func testCachedReplyAndNewMessageRestoreWithoutPagingOrLoadingDiffs() async {
        let app = connectedWorkspace()
        let session = "reading"
        app.activeSessionID = session
        app.restoredThreadHistories.insert(session)
        let reply = ChatMessage(role: .assistant, content: "cached", isResponseComplete: true)
        let next = ChatMessage(role: .user, content: "next")
        app.messagesBySession[session] = [reply]
        let snap = SnapshotPayload(projects: [], sessions: [], activeSessionID: session,
                                   activeSessionMessages: [next], activeSessionHasMore: true, seq: 3,
                                   historyOnly: true, historyOrder: [reply.id, next.id])
        app.handle(.inbound(.init(from: desktop.publicKey, fromHex: desktop.publicKeyHex, payload: .snapshot(snap))))
        XCTAssertEqual(app.messagesBySession[session], [reply, next])
        XCTAssertTrue(app.hasMoreMessages(sessionID: session))
        app.threadChanges = .init(clientRequestID: UUID(), sessionID: session, ok: true, turnEdits: [], uncommitted: [])
        app.applySessionUpdate(.init(sessionID: session, kind: .statusChanged, fileEditsChanged: true))
        XCTAssertNil(app.threadChanges)
        await Task.yield()
        XCTAssertFalse(app.isLoadingMoreMessages(sessionID: session))
        XCTAssertFalse(app.isLoadingThreadChanges)
    }

    func testClosingChatOnlyUnsubscribesTheMatchingThread() {
        let app = connectedWorkspace()
        app.activeSessionID = "new"
        app.pendingThreadMessageRequest = (UUID(), "new")
        app.leavePairedChat("old")
        XCTAssertEqual(app.activeSessionID, "new")
        XCTAssertNotNil(app.pendingThreadMessageRequest)
        app.leavePairedChat("new")
        XCTAssertNil(app.activeSessionID)
        XCTAssertNil(app.pendingThreadMessageRequest)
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
