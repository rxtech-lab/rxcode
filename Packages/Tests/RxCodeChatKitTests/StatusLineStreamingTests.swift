#if os(macOS)
import AppKit
import RxCodeCore
import SwiftUI
import Testing
import ViewInspector
@testable import RxCodeChatKit

@MainActor
struct StatusLineStreamingTests {
    /// Reading `messages` in the footer's body would rebuild every layout
    /// candidate, including its menus, for each streamed chunk.
    @Test func streamedTextDoesNotInvalidateTheFooter() throws {
        let bridge = ChatBridge()
        bridge.messages = [ChatMessage(role: .assistant, content: "Start", isStreaming: true)]
        let footer = StatusLineView().environment(bridge)
        let invalidations = Counter()
        let layouts = withObservationTracking {
            try? footer.inspect().find(ViewType.ViewThatFits.self)
        } onChange: { invalidations.value += 1 }
        try #require(layouts != nil)

        bridge.messages[0].appendText(" more")
        #expect(invalidations.value == 0)
        // The same tracking does notice state the footer shows.
        bridge.lastTurnContextUsedPercentage = 40
        #expect(invalidations.value == 1)
    }

    @Test func responseDurationCountsOnlyReplies() {
        var question = ChatMessage(role: .user, content: "Go")
        question.duration = 100
        var first = ChatMessage(role: .assistant, content: "One")
        first.duration = 2
        var second = ChatMessage(role: .assistant, content: "Two")
        second.duration = 3.5
        let streaming = ChatMessage(role: .assistant, content: "Three", isStreaming: true)
        #expect(ResponseDurationReader.total(of: [question, first, second, streaming]) == 5.5)
        #expect(ResponseDurationReader.total(of: []) == 0)
    }

    /// The window asks for its minimum size on every update. Measuring the footer at
    /// that width makes `ViewThatFits` rebuild the narrow layout, then the visible one.
    @Test func windowSizingNeverMeasuresTheFooterContent() {
        func narrowMeasurements(isolated: Bool) -> Int {
            let counter = Counter()
            let host = NSHostingView(rootView: FooterFixture(counter: counter, isolated: isolated))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.setContentSize(NSSize(width: 600, height: 200))
            window.layoutIfNeeded()
            window.contentView = nil
            return counter.value
        }
        #expect(narrowMeasurements(isolated: true) == 0)
        #expect(narrowMeasurements(isolated: false) > 0)
    }
}

private final class Counter: @unchecked Sendable { var value = 0 }

/// Counts how often its content is measured narrower than the window.
private struct WidthProbe: Layout {
    let counter: Counter

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if let width = proposal.width, width < 600 { counter.value += 1 }
        return proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
}

private struct FooterFixture: View {
    let counter: Counter
    let isolated: Bool

    var body: some View {
        VStack(spacing: 0) {
            Color.clear
            if isolated {
                StatusLineLayout { WidthProbe(counter: counter) { Color.clear } }.frame(height: 28)
            } else {
                WidthProbe(counter: counter) { Color.clear }.frame(height: 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
