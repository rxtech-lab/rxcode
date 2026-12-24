#if os(macOS)
import AppKit
import Testing
@testable import RxCodeChatKit

// A busy main actor can resume the layout poll after the animation has ended.
// Capture intermediate positions synchronously as AppKit changes the bounds.
@MainActor
final class TranscriptScrollObservation: NSObject {
    private let startingOffset: CGFloat
    private(set) var sawIntermediateOffset = false

    init(clip: NSClipView) {
        startingOffset = clip.bounds.minY
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged(_:)), name: NSView.boundsDidChangeNotification, object: clip
        )
    }

    @objc private func boundsChanged(_ notification: Notification) {
        guard let clip = notification.object as? NSClipView, let document = clip.documentView,
              clip.bounds.minY > startingOffset + 2,
              clip.documentVisibleRect.maxY < document.bounds.maxY - 2 else { return }
        sawIntermediateOffset = true
    }
}

extension TranscriptMessageSliderTests {
    func sliderPoint(in host: NSView) -> CGPoint {
        CGPoint(x: host.bounds.maxX - 10, y: host.bounds.midY)
    }

    func sliderTakesPointer(in host: NSView, over scroll: NSScrollView) -> Bool {
        guard let hit = host.hitTest(sliderPoint(in: host)) else { return false }
        return !hit.isDescendant(of: scroll)
    }

    func scrollWheel(_ lines: Int32, at point: CGPoint, in host: NSView) throws {
        let hit = try #require(host.hitTest(point))
        let window = try #require(host.window)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: lines, wheel2: 0, wheel3: 0))
        let screenPoint = window.convertPoint(toScreen: host.convert(point, to: nil))
        wheel.location = CGPoint(x: screenPoint.x, y: CGDisplayBounds(CGMainDisplayID()).height - screenPoint.y)
        hit.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
    }

    func waitForScrollableTable(in host: NSView) async throws -> NSTableView? {
        let ready = try await waitForLayout(in: host) {
            guard let table = findView(NSTableView.self, in: host),
                  let clip = table.enclosingScrollView?.contentView, clip.bounds.minY >= 12 else { return false }
            return findView(TranscriptScrollReader.Reader.self, in: table)?.surface != nil
        }
        return ready ? findView(NSTableView.self, in: host) : nil
    }

    func waitForLayout(in host: NSView, until ready: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            host.layoutSubtreeIfNeeded()
            host.window?.displayIfNeeded()
            if ready() { return true }
            try await Task.sleep(for: .milliseconds(16))
        } while ContinuousClock.now < deadline
        return false
    }

    func findView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { findView(type, in: $0) }.first
    }
}
#endif
