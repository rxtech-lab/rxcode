import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCodeMobile

final class MobileAgentHistoryTests: XCTestCase {
    @MainActor
    func testDeletedProjectPromptStaysHiddenAfterRefreshAndRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let session = UUID().uuidString
        let peer = "desktop"
        let prompt = ChatMessage(role: .user, content: "Check the build.")
        let reply = ChatMessage(role: .assistant, content: "Done.", isResponseComplete: true)
        let repeatPrompt = ChatMessage(role: .user, content: prompt.content)
        let page = [prompt, reply, repeatPrompt]
        let state = MobileAppState(agentHistoryCache: cache)
        state.pairedDesktopPubkey = peer
        state.activeSessionID = session
        await state.restoreThreadHistory(session: session, peer: peer)
        state.applyThreadHistoryPage(page, hasMore: true, session: session)
        state.applyAgentMessageDeletion(.init(messageID: prompt.id), session: session)
        state.applySessionUpdate(.init(sessionID: session, kind: .messageUpdated, message: prompt))
        XCTAssertEqual(state.threadHistoryAnchors[session], prompt.id)

        let restored = MobileAppState(agentHistoryCache: cache)
        restored.pairedDesktopPubkey = peer
        restored.activeSessionID = session
        await restored.restoreThreadHistory(session: session, peer: peer)
        let source = MobileMacChatSource(state: restored, sessionID: session)
        XCTAssertEqual(source.displayedMessages(agentConversation: false), [reply, repeatPrompt])
        restored.applyThreadHistoryPage(page, hasMore: true, session: session)
        XCTAssertEqual(source.displayedMessages(agentConversation: false), [reply, repeatPrompt])
        XCTAssertEqual(source.messages.map(\.id), page.map(\.id))
        XCTAssertEqual(restored.threadHistoryAnchors[session], prompt.id)
    }

    @MainActor
    func testDirectorySelectionRestoresHistoryBeforeSubscribingAndMergesLiveMessages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let state = MobileAppState(agentHistoryCache: cache)
        let agent = AgentProfile(name: "History")
        let session = "agent-thread"
        state.isPaired = true
        state.pairedDesktopPubkey = "desktop"
        state.activeSessionID = "other-thread"
        state.agentHub = .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: session)])
        let old = ChatMessage(role: .user, content: "Last visit")
        let live = ChatMessage(role: .assistant, content: "New reply", isResponseComplete: true)
        let key = try XCTUnwrap(state.agentHistoryKey(for: agent.id))
        cache.save(MobileAgentHistory(messages: [old]), peer: key.peer, session: key.session)
        let saved = await cache.load(MobileAgentHistory.self, peer: key.peer, session: key.session)
        state.applySessionUpdate(.init(sessionID: session, kind: .messageAppended, message: live))
        state.restoreAgentHistory(try XCTUnwrap(saved), for: key)
        XCTAssertEqual(state.messages(sessionID: session), [old, live])
        XCTAssertEqual(state.activeSessionID, "other-thread")
        XCTAssertNil(state.agentHistoryKey(for: agent.id))

        await state.subscribe(to: session, automaticallyLoadHistory: true)
        state.applyThreadHistoryPage([], hasMore: false, session: session)
        XCTAssertEqual(state.messages(sessionID: session), [old, live])
        let next = ChatMessage(role: .user, content: "Follow-up")
        state.applyThreadHistoryPage([live, next], hasMore: true, session: session)
        XCTAssertEqual(state.messages(sessionID: session), [old, live, next])
        _ = await cache.load(MobileAgentHistory.self, peer: key.peer, session: key.session)
    }

    @MainActor
    func testDirectoryPrefetchCannotRestoreAfterSwitchOrClear() throws {
        let state = MobileAppState()
        let agent = AgentProfile(name: "History")
        state.isPaired = true
        state.pairedDesktopPubkey = "first"
        state.agentHub = .init(agents: [.init(profile: agent, modelLabel: "Codex", primarySessionId: "first-chat")])
        let key = try XCTUnwrap(state.agentHistoryKey(for: agent.id))
        let history = MobileAgentHistory(messages: [.init(role: .user, content: "Private")])
        state.pairedDesktopPubkey = "second"
        state.restoreAgentHistory(history, for: key)
        XCTAssertNil(state.messagesBySession[key.session])
        state.pairedDesktopPubkey = key.peer
        state.agentHub.agents[0].primarySessionId = "new-chat"
        state.restoreAgentHistory(history, for: key)
        XCTAssertNil(state.messagesBySession[key.session])
        state.agentHub.agents[0].primarySessionId = key.session
        state.agentHub.agents[0].profile.lastMessageClearID = UUID()
        state.restoreAgentHistory(history, for: key)
        XCTAssertNil(state.messagesBySession[key.session])
        XCTAssertFalse(state.restoredThreadHistories.contains(key.session))
    }

    func testOlderSnapshotPreservesLiveReadReceipt() {
        var delivered = ChatMessage(role: .user, content: "Follow-up")
        delivered.agentHasRead = false
        var read = delivered
        read.markAgentRead()
        var history = MobileAgentHistory(messages: [read])
        history.apply([delivered], hasMore: false)
        XCTAssertEqual(history.messages, [read])
    }

    func testSparseLiveActivityCannotReplaceInterveningCachedMessages() {
        let question = ChatMessage(role: .user, content: "How did it go?")
        let reply = ChatMessage(role: .assistant, content: "The build passed.", isResponseComplete: true)
        var history = MobileAgentHistory(messages: [question, reply])
        var read = question
        read.markAgentRead()
        let next = ChatMessage(role: .assistant, blocks: [.toolCall(ToolCall(id: "lookup", name: "Read"))])
        history.mergeLive([read, next])
        XCTAssertEqual(history.messages, [read, reply, next])
        XCTAssertEqual(history.nextPageBefore, next.id)
        history.apply([question, reply], hasMore: false, before: next.id)
        XCTAssertEqual(history.messages, [read, reply, next])
        XCTAssertNil(history.nextPageBefore)
    }

    @MainActor
    func testProjectChatRestoresCompletedReplyFromDiskAndKeepsItOnRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = "test-desktop"
        let session = "project-thread"
        let prompt = ChatMessage(role: .user, content: "How is it going?")
        let started = ChatMessage(role: .assistant, isStreaming: true)
        var reply = started
        reply.content = "Finished"
        reply.isStreaming = false
        reply.isResponseComplete = true

        let state = MobileAppState(agentHistoryCache: MobileAgentHistoryCache(root: root))
        state.isPaired = true
        state.pairedDesktopPubkey = peer
        // Subscribe through the normal project-chat entry point. The test
        // has no connected relay.
        await state.subscribe(to: session)
        state.applyThreadHistoryPage([prompt], hasMore: false, session: session)
        state.applySessionUpdate(.init(sessionID: session, kind: .messageAppended, message: started))
        state.applySessionUpdate(.init(sessionID: session, kind: .messageUpdated, message: reply))
        state.applyThreadHistoryPage([prompt], hasMore: false, session: session)
        XCTAssertEqual(state.messages(sessionID: session), [prompt, reply])

        // Wait for enqueued disk writes, then open through a fresh state and
        // cache instance to exercise restoration without a desktop snapshot.
        let saved = await state.agentHistoryCache.load(MobileAgentHistory.self, peer: peer, session: session)
        XCTAssertEqual(saved?.messages, [prompt, reply])
        let reopened = MobileAppState(agentHistoryCache: MobileAgentHistoryCache(root: root))
        reopened.isPaired = true
        reopened.pairedDesktopPubkey = peer
        await reopened.subscribe(to: session)
        XCTAssertEqual(reopened.messages(sessionID: session), [prompt, reply])
        var oldSnapshot = started
        oldSnapshot.isStreaming = false
        reopened.applyThreadHistoryPage([prompt, oldSnapshot], hasMore: false, session: session)
        XCTAssertEqual(reopened.messages(sessionID: session), [prompt, reply])
    }

    func testDisjointRefreshKeepsCachedHistoryAndFillsTheGapInOrder() {
        let messages = (0..<8).map { ChatMessage(role: .user, content: "Message \($0)") }
        var history = MobileAgentHistory(messages: Array(messages[0...2]))
        history.apply(Array(messages[6...7]), hasMore: true)
        XCTAssertEqual(history.messages, Array(messages[0...2]) + Array(messages[6...7]))
        XCTAssertEqual(history.nextPageBefore, messages[6].id)

        history.apply(Array(messages[3...5]), hasMore: true, before: messages[6].id)
        XCTAssertEqual(history.messages, messages)
        XCTAssertEqual(history.nextPageBefore, messages[3].id)
        history.apply([], hasMore: false, before: messages[6].id)
        XCTAssertEqual(history.nextPageBefore, messages[3].id)
        history.apply(Array(messages[0...2]), hasMore: false, before: messages[3].id)
        XCTAssertEqual(history.messages, messages)
        XCTAssertNil(history.nextPageBefore)

        var edited = messages[6]
        edited.content = "Updated by the Mac"
        history.apply([edited, messages[7]], hasMore: true)
        XCTAssertEqual(history.messages, Array(messages[..<6]) + [edited, messages[7]])
        XCTAssertNil(history.nextPageBefore)
        history.apply([], hasMore: false)
        XCTAssertEqual(history.messages.count, 8)
    }

    func testSavedHistoryIsScopedToPeerAndSessionAndRemovedOnUnpair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = MobileAgentHistoryCache(root: root)
        let message = ChatMessage(role: .user, content: "Last visit")
        cache.save(MobileAgentHistory(messages: [message]), peer: "a", session: "shared/thread")
        cache.save(MobileAgentHistory(), peer: "b", session: "shared/thread")
        let restored = await cache.load(MobileAgentHistory.self, peer: "a", session: "shared/thread")
        let otherThread = await cache.load(MobileAgentHistory.self, peer: "a", session: "another")
        XCTAssertEqual(restored?.messages, [message])
        XCTAssertNil(otherThread)
        cache.prune(keeping: ["b"])
        let removed = await cache.load(MobileAgentHistory.self, peer: "a", session: "shared/thread")
        let retained = await cache.load(MobileAgentHistory.self, peer: "b", session: "shared/thread")
        XCTAssertNil(removed)
        XCTAssertEqual(retained?.messages, [])
    }

    @MainActor
    func testConversationShowsTextFromMixedMessagesAndOmitsToolOnlyRows() {
        let tool = MessageBlock.toolCall(ToolCall(id: "read", name: "Read", input: [:]))
        let question = ChatMessage(role: .user, content: "How is it going?")
        let hidden = ChatMessage(role: .assistant, blocks: [tool], isStreaming: true)
        let send = ToolCall(id: "send", name: AgentMessagingTool.Kind.text.rawValue,
                            input: ["text": .string("Nearly done")], result: "Sent.")
        let reply = ChatMessage(role: .assistant, blocks: [.text("Private notes"), .toolCall(send)])
        let rows = ChatTranscriptListItem.items(for: [question, hidden, reply], agentConversation: true)
        XCTAssertEqual(rows.count, 2)
        guard case .message(let visible) = rows.last?.kind else { return XCTFail("Missing reply") }
        XCTAssertEqual(visible.id, reply.id)
        XCTAssertEqual(visible.content, "Nearly done")
        XCTAssertTrue(visible.toolCalls.isEmpty)
        XCTAssertEqual(reply.toolCalls.count, 1)
    }
}
