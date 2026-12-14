import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentTranscriptScrollTests: XCTestCase {
    private func collection(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        return view.subviews.lazy.compactMap { self.collection(in: $0) }.first
    }

    func testOlderPagesKeepLatestBubbleInPlace() async throws {
        try await checkPosition(readingOffset: 0)
    }

    func testOlderPagesKeepReadingPositionJustAboveBottom() async throws {
        try await checkPosition(readingOffset: 54)
    }

    private func checkPosition(readingOffset: CGFloat) async throws {
        let state = MobileAppState()
        var messages = (1...30).map { ChatMessage(role: .assistant, content: "Earlier message \($0)", isResponseComplete: true) }
        messages.append(ChatMessage(role: .user, content: "What is the status?"))
        messages.append(ChatMessage(role: .assistant, content: "Waiting for approval.", isResponseComplete: true))
        func transcript(loading: Bool, atBottom: Bool = true) -> some View {
            let snapshot = MobileChatTranscriptSnapshot(
                agentConversation: true, sessionID: "history", messages: messages,
                isLoadingPrevious: loading, showsEndLoading: false, isStreaming: false, isThinking: false,
                shouldScrollToBottom: false, scrollToBottomAnimated: false, hasMorePrevious: false,
                tailSpacer: MobileTranscriptLayout.agentTail
            )
            return MobileChatTranscript(state: state, snapshot: snapshot, isAtBottom: .constant(atBottom), loadMorePrevious: {})
                .frame(width: 378, height: 500)
                .environment(\.isAgentConversation, true)
                .environment(\.showsTranscriptMessageSlider, false)
        }

        let host = UIHostingController(rootView: transcript(loading: true))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        let list = try XCTUnwrap(collection(in: host.view))
        func latestBubbleY() throws -> CGFloat {
            let row = IndexPath(item: list.numberOfItems(inSection: 0) - 2, section: 0)
            let frame = try XCTUnwrap(list.layoutAttributesForItem(at: row)).frame
            return frame.minY - list.contentOffset.y
        }
        // A small drag keeps the native list inside its near-bottom tolerance.
        list.contentOffset.y -= readingOffset
        list.layoutIfNeeded()
        let initial = try latestBubbleY()
        XCTAssertTrue((0..<list.bounds.height).contains(initial))
        for page in 1...3 {
            messages.insert(contentsOf: (1...30).map { index in
                ChatMessage(role: .assistant, content: "Earlier connection error \(page)-\(index). Please try again later.",
                            isResponseComplete: true, isError: true)
            }, at: 0)
            host.rootView = transcript(loading: page < 3, atBottom: readingOffset == 0)
            var maxDrift: CGFloat = 0
            // Sample during the animation. The final resting position alone hides the jump.
            for _ in 0..<28 {
                try await Task.sleep(for: .milliseconds(16))
                maxDrift = max(maxDrift, abs(try latestBubbleY() - initial))
            }
            // The list includes top and bottom spacing and, until the last page, a loading row.
            XCTAssertEqual(list.numberOfItems(inSection: 0), messages.count + (page < 3 ? 3 : 2))
            XCTAssertLessThanOrEqual(maxDrift, 1, "Latest bubble moved while loading page \(page)")
        }
    }
}
