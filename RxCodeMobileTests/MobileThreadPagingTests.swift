import RxCodeCore
import RxCodeSync
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileThreadPagingTests: XCTestCase {
    private struct Offline: LocalizedError {
        var errorDescription: String? { "The Mac is offline." }
    }

    private let project = Project(name: "Paged project", path: "/tmp/paged")
    private var threads: [SessionSummary] = []
    private var requests: [ThreadPageRequest] = []
    private var isOffline = false
    private var sequence: UInt64 = 0

    override func setUp() async throws {
        threads = (0..<115).map { index in
            SessionSummary(id: "t\(index)", projectId: project.id, title: "Thread \(index)",
                           updatedAt: Date(timeIntervalSince1970: 1_790_000_000 + Double(index) * 600),
                           isPinned: false, isArchived: index < 40)
        }
        requests = []
        isOffline = false
        sequence = 0
    }

    private func makeState() -> MobileAppState {
        let state = MobileAppState()
        state.pairedDesktopPubkey = state.identity.publicKeyHex
        state.threadPageFixture = { [unowned self] request in
            requests.append(request)
            try await Task.sleep(for: .milliseconds(30))
            if isOffline { throw Offline() }
            let page = ThreadPaging.page(of: threads, for: request)
            return ThreadPageResult(sessions: page.items, cursor: page.cursor, remainingCount: page.remainingCount)
        }
        sendSnapshot(to: state)
        return state
    }

    private func sendSnapshot(to state: MobileAppState, paged: Bool = true) {
        sequence += 1
        let full = SnapshotPayload(projects: [project], sessions: threads.sortedForThreadList(), seq: sequence)
        state.handleInbound(.init(from: state.identity.publicKey, fromHex: state.pairedDesktopPubkey,
                                  payload: .snapshot(paged ? full.pagingThreads() : full)))
    }

    private func wait(_ message: String, until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(condition(), message)
    }

    func testOlderThreadsSurviveSnapshotsAndDeletionsOnTheMac() async throws {
        let state = makeState()
        XCTAssertEqual(state.sessions.count, 30)
        XCTAssertEqual(state.threadCount(in: project.id), 75)
        XCTAssertTrue(state.hasOlderThreads(in: project.id))
        await state.loadOlderThreads(in: project.id)
        XCTAssertEqual(state.sessions.count, 60)
        sendSnapshot(to: state)
        XCTAssertEqual(state.sessions.count, 60)
        await state.loadOlderThreads(in: project.id)
        XCTAssertEqual(state.sessions.count, 75)
        XCTAssertFalse(state.hasOlderThreads(in: project.id))

        threads.removeAll { $0.id == "t50" }
        sendSnapshot(to: state)
        try await wait("The deleted thread leaves the list") { !state.sessions.contains { $0.id == "t50" } }
        XCTAssertEqual(state.sessions.count, 74)
        try await wait("The refresh ends") { state.loadingThreadPages.isEmpty }
    }

    func testReadingDefersDirectoryRefreshUntilLeavingChat() async throws {
        let state = makeState()
        await state.loadOlderThreads(in: project.id)
        state.activeSessionID = "t114"
        threads.removeAll { $0.id == "t60" }
        sendSnapshot(to: state)
        await Task.yield()
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(state.loadedThreadPages.stale.contains(project.id))
        state.leavePairedChat("t114")
        try await wait("The stale page refreshes after closing chat") { !state.sessions.contains { $0.id == "t60" } }
        XCTAssertEqual(requests.count, 2)
    }

    func testAFailedPageCanBeLoadedAgain() async {
        let state = makeState()
        isOffline = true
        await state.loadOlderThreads(in: project.id)
        XCTAssertEqual(state.failedThreadPages, [project.id])
        XCTAssertEqual(state.sessions.count, 30)
        isOffline = false
        await state.loadOlderThreads(in: project.id)
        XCTAssertTrue(state.failedThreadPages.isEmpty)
        XCTAssertEqual(state.sessions.count, 60)
    }

    func testAMacWithoutPagingKeepsTheFullList() {
        let state = makeState()
        sendSnapshot(to: state, paged: false)
        XCTAssertEqual(state.sessions.count, 115)
        XCTAssertFalse(state.hasOlderThreads(in: project.id))
        XCTAssertEqual(state.threadCount(in: project.id), 75)
    }

    func testScrollingLoadsEveryPageOnce() async throws {
        let state = makeState()
        let window = try show(SessionsList(projectID: project.id, selected: .constant(nil), usesSelection: false)
            .environmentObject(state))
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(requests.isEmpty, "Nothing is requested before the end of the list is visible")
        attach("Thread list", window)

        isOffline = true
        try await scroll(window) { state.failedThreadPages.contains(self.project.id) }
        try await scrollToEnd(window)
        attach("Failed page", window)
        XCTAssertEqual(requests.count, 1, "A failed page waits for the person to try again")

        isOffline = false
        await state.loadOlderThreads(in: project.id)
        try await scroll(window) { state.sessions.count == 75 }
        try await scrollToEnd(window)
        try await scrollToEnd(window)
        attach("End of list", window)
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.allSatisfy { !$0.archived })
    }

    func testArchivedThreadsLoadByPage() async throws {
        let state = makeState()
        let window = try show(ArchivedThreadsSheet(projectID: project.id, onOpen: { _ in }).environmentObject(state))
        defer { window.isHidden = true }
        try await wait("The first page loads") { self.requests.count == 1 }
        try await Task.sleep(for: .milliseconds(400))
        attach("Archived threads", window)
        try await scroll(window) { self.requests.count == 2 }
        try await scrollToEnd(window)
        attach("End of archived threads", window)
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy(\.archived))
    }

    private func show(_ view: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { view })
        window.makeKeyAndVisible()
        return window
    }

    private func scrollToEnd(_ window: UIWindow) async throws {
        func find(_ view: UIView) -> UIScrollView? {
            (view as? UIScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        let list = try XCTUnwrap(find(window))
        let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
        list.setContentOffset(CGPoint(x: 0, y: max(end, -list.adjustedContentInset.top)), animated: false)
        try await Task.sleep(for: .milliseconds(200))
    }

    private func scroll(_ window: UIWindow, until condition: () -> Bool) async throws {
        for _ in 0..<60 where !condition() { try await scrollToEnd(window) }
        XCTAssertTrue(condition())
    }

    private func attach(_ name: String, _ window: UIWindow) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
