import XCTest
import Observation
import os
import RxCodeCore
import RxCodeSync
@testable import RxCodeMobile

@MainActor
final class MobileSessionListIndexTests: XCTestCase {
    private let projectID = UUID()

    func testSessionTrafficReportsRedundantMessageWork() {
        let state = MobileAppState()
        let message = ChatMessage(role: .assistant, content: "Live")
        let update = SessionUpdatePayload(sessionID: "chat", kind: .messageUpdated, message: message)
        let append = SessionUpdatePayload(sessionID: "chat", kind: .messageAppended, message: message)
        XCTAssertEqual(state.applySessionUpdate(update), .missingMessage)
        XCTAssertEqual(state.applySessionUpdate(append), .ok)
        XCTAssertEqual(state.applySessionUpdate(append), .duplicateMessage)
        XCTAssertEqual(state.applySessionUpdate(update), .duplicateMessage)
        XCTAssertEqual(state.messages(sessionID: "chat"), [message])
    }

    func testHistoryTimingIgnoresOtherThreadsAndReplacedRequests() {
        let state = MobileAppState()
        let id = UUID()
        state.historyRequestStart = (id, .now)
        state.pendingThreadMessageRequest = (UUID(), "chat")
        state.recordHistoryWait(for: "chat", outcome: .ok)
        XCTAssertEqual(state.historyRequestStart?.id, id)
        state.pendingThreadMessageRequest = (id, "chat")
        state.recordHistoryWait(for: "other", outcome: .ok)
        XCTAssertEqual(state.historyRequestStart?.id, id)
        state.recordHistoryWait(for: "chat", outcome: .ok)
        XCTAssertNil(state.historyRequestStart)
    }

    func testLateFileEditsRefreshVisibleChangesSheetWithoutStreamingTransition() async {
        let state = MobileAppState()
        state.isPaired = true
        state.activeSessionID = "chat"
        state.visibleChangesSession = "chat"
        state.threadChanges = .init(clientRequestID: UUID(), sessionID: "chat", ok: true, turnEdits: [], uncommitted: [])
        let refresh = expectation(description: "Late file edits request a fresh change overview")
        withObservationTracking {
            _ = state.isLoadingThreadChanges
        } onChange: {
            refresh.fulfill()
        }

        // No message count or streaming flag changes, including another edit
        // to an already-recorded file after the turn finished.
        state.applySessionUpdate(.init(sessionID: "chat", kind: .statusChanged, fileEditsChanged: true))
        await fulfillment(of: [refresh], timeout: 2)
    }

    private func invalidates(_ read: () -> Void, on update: () -> Void) -> Bool {
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking(read) {
            changed.withLock { $0 = true }
        }
        update()
        return changed.withLock { $0 }
    }

    func testRepeatedThinkingFlagsDoNotInvalidateChat() {
        let state = MobileAppState()
        func change(_ thinking: Bool) -> Bool {
            invalidates({ _ = state.thinkingSessions }) {
                state.setSessionThinking(sessionID: "chat", isThinking: thinking)
            }
        }
        XCTAssertFalse(change(false))
        XCTAssertTrue(change(true))
        XCTAssertFalse(change(true))
        XCTAssertTrue(change(false))
        XCTAssertFalse(change(false))
    }

    func testRepeatedStreamFlagsLeaveSessionRowsAloneAndFollowRedirects() {
        let state = MobileAppState()
        state.sessions = [session("chat")]
        state.sessionIDRedirects["draft"] = "chat"
        func update(_ streaming: Bool) -> Bool {
            invalidates({ _ = state.sessions }) {
                state.applySessionUpdate(.init(sessionID: "chat", kind: .statusChanged, isStreaming: streaming))
            }
        }
        XCTAssertFalse(update(false))
        XCTAssertTrue(update(true))
        XCTAssertTrue(state.isSessionStreaming("draft"))
        XCTAssertFalse(update(true))
        XCTAssertEqual(state.sessionListIndex.streamingSessionIDs.count, 1)
        XCTAssertTrue(update(false))
        XCTAssertFalse(state.isSessionStreaming("draft"))
        XCTAssertTrue(state.sessionListIndex.streamingSessionIDs.isEmpty)
    }

    func testUnchangedStreamMessageDoesNotRepublishHistory() {
        let state = MobileAppState()
        let message = ChatMessage(role: .assistant, content: "First token", isStreaming: true)
        state.messagesBySession["chat"] = [message]
        func change(_ message: ChatMessage) -> Bool {
            invalidates({ _ = state.messages(sessionID: "chat") }) {
                state.applySessionUpdate(.init(sessionID: "chat", kind: .messageUpdated, message: message))
            }
        }
        XCTAssertFalse(change(message))
        var updated = message
        updated.blocks[0].text = "First token and more"
        XCTAssertTrue(change(updated))
        XCTAssertEqual(state.messages(sessionID: "chat"), [updated])

        updated.isStreaming = false
        XCTAssertTrue(change(updated))
        XCTAssertFalse(state.messages(sessionID: "chat")[0].isStreaming)
    }

    func testStreamUpdatesPreserveLocalDeletionsAndOtherMessages() {
        let state = MobileAppState()
        var first = ChatMessage(role: .assistant, content: "Earlier")
        first.deletedAgentBubbles = ["removed"]
        var tail = ChatMessage(role: .assistant, content: "Live", isStreaming: true)
        state.messagesBySession["chat"] = [first, tail]
        var remote = first
        remote.deletedAgentBubbles = nil
        XCTAssertFalse(invalidates({ _ = state.messages(sessionID: "chat") }) {
            state.applySessionUpdate(.init(sessionID: "chat", kind: .messageUpdated, message: remote))
        })
        remote.blocks[0].text = "Edited"
        state.applySessionUpdate(.init(sessionID: "chat", kind: .messageUpdated, message: remote))
        tail.blocks[0].text = "Live reply"
        state.applySessionUpdate(.init(sessionID: "chat", kind: .messageUpdated, message: tail))
        state.applySessionUpdate(.init(sessionID: "chat", kind: .messageAppended, message: tail))
        first.blocks[0].text = "Edited"
        XCTAssertEqual(state.messages(sessionID: "chat"), [first, tail])
    }

    private func session(_ id: String, time: Double = 1, pinned: Bool = false,
                         archived: Bool = false, parent: String? = nil,
                         project: UUID? = nil) -> SessionSummary {
        SessionSummary(id: id, projectId: project ?? projectID, title: id,
                       updatedAt: Date(timeIntervalSince1970: time), isPinned: pinned,
                       isArchived: archived, isStreaming: archived,
                       parentThreadId: parent, threadLabel: parent == nil ? nil : "Code Review",
                       changedFileCount: 3)
    }

    func testCountsOrderingAndReviewFallback() throws {
        let index = MobileSessionListIndex(sessions: [
            session("parent", time: 4), session("pinned", pinned: true),
            session("review2", time: 3, parent: "parent"),
            session("review1", time: 2, parent: "parent"),
            session("archived", time: 9, archived: true),
            session("orphan", parent: "archived"),
            session("other", project: UUID())
        ])
        let rows = try XCTUnwrap(index.projects[projectID])
        XCTAssertEqual(rows.threadCount, 5)
        XCTAssertEqual(rows.activeJobCount, 1)
        XCTAssertEqual(rows.lastActivity, Date(timeIntervalSince1970: 9))
        XCTAssertEqual(rows.roots.map(\.id), ["pinned", "parent", "orphan"])
        XCTAssertEqual(rows.children["parent"]?.map(\.id), ["review1", "review2"])
    }

    func testPlanSideChatsStayInTheirPlanHistory() throws {
        func sideChat(_ id: String, parent: String = "plan", time: Double = 1, archived: Bool = false) -> SessionSummary {
            SessionSummary(id: id, projectId: projectID, title: id, updatedAt: Date(timeIntervalSince1970: time),
                           isPinned: false, isArchived: archived, isStreaming: id == "newer",
                           parentThreadId: parent, threadLabel: ChatSession.sideChatLabel)
        }
        let plan = SessionSummary(id: "plan", projectId: projectID, title: "Plan", updatedAt: Date(),
                                  isPinned: false, isArchived: false, isStreaming: false,
                                  threadLabel: ChatSession.codingPlanLabel)
        let index = MobileSessionListIndex(sessions: [
            sideChat("older"), plan, sideChat("newer", time: 2), sideChat("archived", archived: true),
            session("review", parent: "plan"), session("chat"), sideChat("other", parent: "chat")
        ])
        let rows = try XCTUnwrap(index.projects[projectID])
        XCTAssertEqual(index.planSideChats["plan"]?.map(\.id), ["newer", "older"])
        XCTAssertEqual(rows.children["plan"]?.map(\.id), ["review"])
        XCTAssertEqual(rows.children["chat"]?.map(\.id), ["other"])
        XCTAssertEqual(rows.threadCount, 4)
        XCTAssertTrue(index.streamingSessionIDs.contains("newer"))
    }

    func testIndexTracksReplacementRemovalAndStreamingMetadata() {
        let state = MobileAppState()
        state.sessions = [session("parent"), session("review", parent: "parent")]
        state.updateSessionStreamingFlag(sessionID: "review", isStreaming: true)
        let rows = state.sessionListIndex.projects[projectID]
        XCTAssertEqual(rows?.activeJobCount, 1)
        XCTAssertEqual(rows?.children["parent"]?.first?.threadLabel, "Code Review")
        XCTAssertEqual(rows?.children["parent"]?.first?.changedFileCount, 3)
        state.sessions.removeAll { $0.id == "parent" }
        XCTAssertEqual(state.sessionListIndex.projects[projectID]?.roots.map(\.id), ["review"])
        state.sessions = []
        XCTAssertTrue(state.sessionListIndex.projects.isEmpty)
    }

    func testLargeHistoryPreservesEveryVisibleThread() {
        let sessions = (0..<5_000).map { session("thread-\($0)", time: Double($0)) }
        let index = MobileSessionListIndex(sessions: sessions)
        XCTAssertEqual(index.projects[projectID]?.roots.count, 5_000)
        XCTAssertEqual(index.projects[projectID]?.roots.first?.id, "thread-4999")
    }

    func testBackgroundStreamWithLargeSessionList() {
        let state = MobileAppState()
        let id = "thread-4999"
        state.pairedDesktopPubkey = state.identity.publicKeyHex
        state.sessions = (0..<5_000).map { session("thread-\($0)", time: Double($0)) }
        state.updateSessionStreamingFlag(sessionID: id, isStreaming: true)
        var tail = ChatMessage(role: .assistant, content: "Start", isStreaming: true)
        state.messagesBySession[id] = (0..<500).map { ChatMessage(role: .user, content: "Message \($0)") } + [tail]
        let updates = (1...100).map { step in
            tail.blocks[0].text = "Update \(step)"
            return RelayClient.Inbound(from: state.identity.publicKey, fromHex: state.pairedDesktopPubkey,
                payload: .sessionUpdate(.init(sessionID: id, kind: .messageUpdated, message: tail, isStreaming: true)))
        }

        // Measure delivery on the main actor separately from fixture setup and decoding.
        measure {
            for update in updates { state.handleInbound(update) }
        }
        XCTAssertEqual(state.messages(sessionID: id).last, tail)
        XCTAssertEqual(state.messages(sessionID: id).count, 501)
        XCTAssertTrue(state.isSessionStreaming(id))
    }
}
