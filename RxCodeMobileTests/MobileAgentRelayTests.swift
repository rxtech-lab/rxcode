import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentRelayTests: XCTestCase {
    func testMainChatReviewsHelperPlansWithoutLoadingTheirTranscripts() {
        let state = MobileAppState()
        state.pairedDesktopPubkey = "desktop"
        state.sessionIDRedirects = ["pending-main": "main", "pending-helper": "helper"]
        let first = RelayedPlanPayload(sessionID: "pending-main", subagent: .init(sessionID: "pending-helper", title: "Build"),
                                       toolUseID: "plan", markdown: "# Build")
        let second = RelayedPlanPayload(sessionID: "main", subagent: .init(sessionID: "other-helper", title: "Test"),
                                        toolUseID: "plan", markdown: "# Test")
        func receive(_ plans: [RelayedPlanPayload]?, from peer: String = "desktop") {
            let queue = ConfirmationQueuePayload(confirmations: [], relayedPlans: plans)
            state.handleInbound(.init(from: state.identity.publicKey, fromHex: peer, payload: .confirmationQueue(queue)))
        }
        receive([first, second])
        let reviews = state.planReviews(sessionID: "main")
        XCTAssertEqual(reviews.map(\.sessionID), ["helper", "other-helper"])
        XCTAssertEqual(reviews.map(\.plan.markdown), ["# Build", "# Test"])
        XCTAssertEqual(Set(reviews.map(\.id)).count, 2)
        XCTAssertTrue(state.planReviews(sessionID: "unrelated").isEmpty)
        receive([], from: "inactive-desktop")
        XCTAssertEqual(state.planReviews(sessionID: "main"), reviews)
        receive([second])
        XCTAssertEqual(state.planReviews(sessionID: "pending-main"), Array(reviews.suffix(1)))
        receive(nil)
        XCTAssertTrue(state.planReviews(sessionID: "main").isEmpty)
    }

    func testSubagentPromptsAreSharedOnlyWithTheirMainConversation() {
        let state = MobileAppState()
        state.sessionIDRedirects = ["pending-main": "main", "pending-helper": "helper"]
        let source = SubagentPromptSource(sessionID: "pending-helper", title: "Build")
        state.pendingQuestions = [.init(toolUseID: "question", sessionID: "pending-main", toolInputJSON: "{}", subagent: source)]
        state.pendingConfirmations = [.init(id: "permission", sessionID: "pending-main", projectID: nil, title: "Allow Bash?",
            message: nil, confirmLabel: "Allow", cancelLabel: "Deny", isDestructive: false,
            permission: .init(toolName: "Bash", summary: "swift test", inputJSON: "{}"), subagent: source)]
        for session in ["main", "helper"] {
            XCTAssertEqual(state.pendingQuestions(sessionID: session).map(\.toolUseID), ["question"])
            XCTAssertEqual(MobileMacChatSource(state: state, sessionID: session).permissions.map(\.id), ["permission"])
        }
        XCTAssertTrue(state.pendingQuestions(sessionID: "other").isEmpty)
        XCTAssertTrue(state.pendingConfirmations(sessionID: "other").isEmpty)
        state.pendingQuestions = []
        state.pendingConfirmations = []
        XCTAssertTrue(state.pendingQuestions(sessionID: "main").isEmpty)
        XCTAssertTrue(state.pendingConfirmations(sessionID: "main").isEmpty)
    }

    func testOnlyVisibleSupportedAgentChatCanSelectRelayStream() {
        XCTAssertNotNil(target(visible: true, supported: true))
        XCTAssertNil(target(visible: false, supported: true))
        XCTAssertNil(target(visible: true, supported: false))
        XCTAssertNil(target(visible: true, supported: true, account: nil))
        XCTAssertNil(target(visible: true, supported: true, producerAccount: "another-account"))
        XCTAssertNil(target(visible: true, supported: true, peer: ""))
        XCTAssertNil(target(visible: true, supported: true, session: MobileDraftSessionID.make(projectID: UUID())))
    }

    func testReplayUsesFIFOVersionsWithoutReplacingNewerLiveMessage() {
        let earlier = ChatMessage(role: .user, content: "First", timestamp: Date(timeIntervalSince1970: 1))
        let draft = ChatMessage(role: .assistant, content: "Par", isStreaming: true, timestamp: Date(timeIntervalSince1970: 2))
        var reply = draft
        reply.content = "Complete"
        reply.isStreaming = false
        reply.isResponseComplete = true

        let first = entry(earlier, revision: 1)
        let second = entry(draft, revision: 2)
        let final = entry(reply, revision: 3, kind: .messageUpdated)
        var history = MobileAgentRelayHistory(messageRevisions: [reply.id: 3])
        var messages = [reply]
        history.apply(page([first, second, final]), session: "agent-session", messages: &messages)
        history.apply(page([first, second, final]), session: "agent-session", messages: &messages)

        XCTAssertEqual(messages, [earlier, reply])
        XCTAssertEqual(history.cursor, final.cursor)
        XCTAssertEqual(history.messageRevisions, [earlier.id: 1, reply.id: 3])
    }

    func testQueuedCompletionCannotRollBackANewerLiveTurn() {
        let finish = AgentRelayEntry(id: UUID(), cursor: "finished",
            update: .init(sessionID: "agent-session", kind: .statusChanged, isStreaming: false, agentRelayRevision: 3))
        var history = MobileAgentRelayHistory(snapshotRevision: 1)
        var messages: [ChatMessage] = []
        XCTAssertTrue(history.apply(page([finish]), session: "agent-session", messages: &messages))

        XCTAssertTrue(history.acceptStreamingRevision(4))
        XCTAssertFalse(history.apply(page([finish]), session: "agent-session", messages: &messages))
    }

    func testSnapshotMatchingHiddenRelayTailStillLoadsEarlierChat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let selected = try XCTUnwrap(target(visible: true, supported: true))
        let state = makeState(cache, selected)
        let session = selected.session
        await state.restoreThreadHistory(session: session, peer: selected.peer)

        let earlier = ChatMessage(role: .user, content: "How did the build go?")
        let tool = ChatMessage(role: .assistant, blocks: [.toolCall(ToolCall(id: "lookup", name: "Read"))])
        let subscription = try XCTUnwrap(state.agentRelaySubscription)
        XCTAssertTrue(state.applyAgentRelayPage(page([entry(tool, revision: 1)]), to: subscription))
        XCTAssertTrue(ChatTranscriptListItem.items(for: state.messages(sessionID: session), agentConversation: true).isEmpty)
        state.applyThreadHistoryPage([tool], hasMore: true, session: session, agentRelayRevision: 1)
        XCTAssertTrue(state.hasMoreMessages(sessionID: session))
        XCTAssertEqual(state.threadHistoryAnchors[session], tool.id)

        let reopened = makeState(cache, selected)
        await reopened.restoreThreadHistory(session: session, peer: selected.peer)
        XCTAssertTrue(reopened.hasMoreMessages(sessionID: session))
        reopened.applyThreadHistoryPage([earlier], hasMore: false, session: session, before: tool.id)
        XCTAssertEqual(reopened.messages(sessionID: session), [earlier, tool])
        XCTAssertFalse(reopened.hasMoreMessages(sessionID: session))
        _ = await cache.load(MobileAgentHistory.self, peer: selected.peer, session: session)
    }

    func testReopeningHiddenOnlyCacheWithNoAnchorRequiresNewSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let selected = try XCTUnwrap(target(visible: true, supported: true))
        let state = makeState(cache, selected)
        let tool = ChatMessage(role: .assistant, blocks: [.toolCall(ToolCall(id: "lookup", name: "Read"))])
        var relay = try XCTUnwrap(state.agentRelayHistory[selected.session])
        relay.cursor = "already-replayed"
        relay.snapshotRevision = 1
        cache.save(MobileAgentHistory(messages: [tool], relay: relay), peer: selected.peer, session: selected.session)

        await state.restoreThreadHistory(session: selected.session, peer: selected.peer)
        XCTAssertEqual(state.agentRelayHistory[selected.session]?.needsSnapshot, true)
        XCTAssertEqual(state.agentRelayHistory[selected.session]?.cursor, relay.cursor)
        state.applyThreadHistoryPage([tool], hasMore: true, session: selected.session, agentRelayRevision: 1)
        XCTAssertEqual(state.agentRelayHistory[selected.session]?.needsSnapshot, false)
        XCTAssertEqual(state.threadHistoryAnchors[selected.session], tool.id)
        _ = await cache.load(MobileAgentHistory.self, peer: selected.peer, session: selected.session)
    }

    func testCheckpointSurvivesReopenAndRejectsPreviousSubscriptionAfterSwitch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let selected = try XCTUnwrap(target(visible: true, supported: true))
        let state = makeState(cache, selected)
        let baseline = ChatMessage(role: .user, content: "Before disconnect")
        let offline = ChatMessage(role: .assistant, content: "While the phone was offline")
        await state.restoreThreadHistory(session: selected.session, peer: selected.peer)
        state.applyThreadHistoryPage([baseline], hasMore: false, session: selected.session, agentRelayRevision: 1)

        let subscription = try XCTUnwrap(state.agentRelaySubscription)
        let queued = entry(offline, revision: 2)
        XCTAssertTrue(state.applyAgentRelayPage(page([queued]), to: subscription))
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.agentRelaySubscription?.caughtUp, false)
        XCTAssertTrue(state.applyAgentRelayPage(.init(entries: [], cursor: queued.cursor, gap: false), to: subscription))
        XCTAssertEqual(state.agentRelaySubscription?.caughtUp, true)
        state.relaySuspendedForBackground = true
        state.handle(.pathChanged(peerHex: selected.peer, path: .directLAN, rttMillis: 5))
        XCTAssertEqual(state.agentRelaySubscription?.caughtUp, false)
        XCTAssertEqual(state.messages(sessionID: selected.session), [baseline, offline])

        let reopened = makeState(cache, selected)
        await reopened.restoreThreadHistory(session: selected.session, peer: selected.peer)
        XCTAssertEqual(reopened.messages(sessionID: selected.session), [baseline, offline])
        XCTAssertEqual(reopened.agentRelayHistory[selected.session]?.cursor, queued.cursor)
        XCTAssertEqual(reopened.agentRelayHistory[selected.session]?.snapshotRevision, 1)
        let reopenedSubscription = try XCTUnwrap(reopened.agentRelaySubscription)
        XCTAssertTrue(reopened.applyAgentRelayPage(page([queued]), to: reopenedSubscription))
        XCTAssertEqual(reopened.messages(sessionID: selected.session), [baseline, offline])

        reopened.activeSessionID = "project-chat"
        XCTAssertFalse(reopened.hasActiveAgentRelayReplay)
        XCTAssertFalse(reopened.applyAgentRelayPage(page([entry(ChatMessage(role: .user, content: "Late"), revision: 3)]),
                                                    to: reopenedSubscription))
        XCTAssertEqual(reopened.messages(sessionID: selected.session), [baseline, offline])
    }

    func testGapAndProducerRepairMarkerRequestFreshBaseline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = try XCTUnwrap(target(visible: true, supported: true))
        let state = makeState(MobileAgentHistoryCache(root: root), selected)
        await state.restoreThreadHistory(session: selected.session, peer: selected.peer)
        let subscription = try XCTUnwrap(state.agentRelaySubscription)

        let cached = ChatMessage(role: .user, content: "Cached")
        state.applyThreadHistoryPage([cached], hasMore: false, session: selected.session, agentRelayRevision: 1)
        let afterGap = ChatMessage(role: .assistant, content: "Retained")
        let saved = entry(afterGap, revision: 3)
        XCTAssertTrue(state.applyAgentRelayPage(.init(entries: [saved], cursor: saved.cursor, gap: true), to: subscription))
        XCTAssertFalse(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.messages(sessionID: selected.session), [cached, afterGap])

        let missing = ChatMessage(role: .user, content: "Pruned")
        state.applyThreadHistoryPage([cached, missing, afterGap], hasMore: false, session: selected.session, agentRelayRevision: 3)
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.messages(sessionID: selected.session), [cached, missing, afterGap])

        let marker = AgentRelayEntry(id: UUID(), cursor: "barrier",
            update: .init(sessionID: selected.session, kind: .statusChanged, agentRelayRevision: 4),
            requiresSnapshot: true)
        XCTAssertTrue(state.applyAgentRelayPage(page([marker]), to: subscription))
        XCTAssertFalse(state.hasActiveAgentRelayReplay)
        XCTAssertEqual(state.agentRelayHistory[selected.session]?.cursor, "barrier")

        state.applyThreadHistoryPage([cached, missing, afterGap], hasMore: false, session: selected.session, agentRelayRevision: 3)
        XCTAssertFalse(state.hasActiveAgentRelayReplay)
        state.applyThreadHistoryPage([cached, missing, afterGap], hasMore: false, session: selected.session, agentRelayRevision: 4)
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
        XCTAssertTrue(state.applyAgentRelayPage(page([marker]), to: subscription))
        XCTAssertTrue(state.hasActiveAgentRelayReplay)
    }

    func testCheckpointDoesNotCrossAccountOrRelay() throws {
        let original = try XCTUnwrap(target(visible: true, supported: true))
        let other = try XCTUnwrap(target(visible: true, supported: true, account: "other"))
        var history = MobileAgentRelayHistory()
        history.select(original)
        history.cursor = "last-event"
        history.snapshotRevision = 4
        XCTAssertTrue(history.canResume)

        history.select(other)
        XCTAssertNil(history.cursor)
        XCTAssertFalse(history.canResume)
    }

    private func target(visible: Bool, supported: Bool, account: String? = "account", producerAccount: String? = nil,
                        peer: String = "paired-mac", session: String = "agent-session") -> MobileAgentRelayTarget? {
        MobileAgentRelayTarget(session: session, peer: peer, account: account,
            producerAccountTag: (producerAccount ?? account).map { AgentRelayAccount.tag(for: $0) }, relayURL: URL(string: "wss://relaycode.rxlab.app/ws")!, isVisibleAgentChat: visible, supportsRelay: supported)
    }

    private func entry(_ message: ChatMessage, revision: UInt64,
                       kind: SessionUpdatePayload.Kind = .messageAppended) -> AgentRelayEntry {
        AgentRelayEntry(id: UUID(), cursor: "cursor-\(revision)",
            update: .init(sessionID: "agent-session", kind: kind, message: message, agentRelayRevision: revision))
    }

    private func page(_ entries: [AgentRelayEntry]) -> AgentRelayPage {
        AgentRelayPage(entries: entries, cursor: entries.last?.cursor ?? "", gap: false)
    }

    private func makeState(_ cache: MobileAgentHistoryCache, _ target: MobileAgentRelayTarget) -> MobileAppState {
        let state = MobileAppState(agentHistoryCache: cache)
        state.isPaired = true
        state.pairedDesktopPubkey = target.peer
        state.relayURL = target.relayURL
        state.activeSessionID = target.session
        state.agentHub.agentRelayAccountTag = target.accountTag
        state.agentRelaySubscription = .init(target: target)
        var history = MobileAgentRelayHistory()
        history.select(target)
        state.agentRelayHistory[target.session] = history
        return state
    }
}
