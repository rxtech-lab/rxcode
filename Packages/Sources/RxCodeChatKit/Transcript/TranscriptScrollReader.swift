import SwiftUI

// A reader inside a hosted row finds its own transcript. Recycled rows share
// the same observation and the native list keeps its scrolling delegate.
#if os(macOS)
import AppKit

/// Follow the current measured bottom on display frames. A new line can move
/// the destination mid-flight without restarting an animation or queuing work.
final class TranscriptLiveScroll: NSObject {
    var isEnabled = false {
        didSet { if !isEnabled { cancel() } }
    }
    var reduceMotion = false
    private weak var table: NSTableView?
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    private var nativeInsertionEnd: CFTimeInterval = 0
    private var rowCount = 0

    func attach(to table: NSTableView) {
        cancel()
        self.table = table
        rowCount = table.numberOfRows
    }

    func contentResized(grew: Bool) {
        guard let table else { return }
        if table.numberOfRows != rowCount {
            rowCount = table.numberOfRows
            // MessageList animates insertions itself. Only correct the
            // difference between estimated and measured heights afterwards.
            nativeInsertionEnd = CACurrentMediaTime() + 0.25
        }
        guard grew, isEnabled, link == nil else { return }
        lastFrame = CACurrentMediaTime()
        let link = table.displayLink(target: self, selector: #selector(advance))
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advance(_ link: CADisplayLink) {
        guard let table, table.window != nil, let scroll = table.enclosingScrollView else {
            cancel()
            return
        }
        let now = link.targetTimestamp
        let elapsed = max(0, now - lastFrame)
        lastFrame = now
        guard reduceMotion || now >= nativeInsertionEnd else { return }

        let clip = scroll.contentView
        var target = clip.bounds
        target.origin.y = table.frame.maxY - target.height
        let end = clip.constrainBoundsRect(target).minY
        let distance = end - clip.bounds.minY
        guard distance > 0.5 else {
            cancel()
            return
        }
        // Exponential easing is independent of display refresh rate. Always
        // advance at least one point so AppKit rounding cannot stall the tail.
        let step = reduceMotion ? distance : max(1, distance * (1 - exp(-elapsed / 0.065)))
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: min(end, clip.bounds.minY + step)))
        scroll.reflectScrolledClipView(clip)
        if step >= distance { cancel() }
    }

    func cancel() {
        link?.invalidate()
        link = nil
    }
}

@Observable
final class TranscriptScrollSurface: NSObject {
    private(set) var hasReservedTail = false
    @ObservationIgnored private var pendingTailMeasurement = false
    let liveFollow = TranscriptLiveScroll()
    private let onUserScroll: (Int, Bool) -> Void
    @ObservationIgnored private weak var table: NSTableView?
    @ObservationIgnored private var liveScrolling = false
    @ObservationIgnored private var lastOffsetY: CGFloat = 0
    @ObservationIgnored private var lastContentHeight: CGFloat = 0

    init(onUserScroll: @escaping (Int, Bool) -> Void) {
        self.onUserScroll = onUserScroll
    }

    /// The native table keeps space for a short reply in its last, spacer row.
    var reservedTailHeight: CGFloat {
        guard let table, table.numberOfRows > 0 else { return 0 }
        let height = table.rect(ofRow: table.numberOfRows - 1).height
        return height > 1 ? height : 0
    }

    func attach(to table: NSTableView) {
        guard self.table !== table, let scroll = table.enclosingScrollView else { return }
        let center = NotificationCenter.default
        center.removeObserver(self)
        liveFollow.attach(to: table)
        self.table = table
        scheduleTailMeasurement()
        liveScrolling = false
        lastOffsetY = scroll.contentView.bounds.minY
        lastContentHeight = table.frame.height
        center.addObserver(self, selector: #selector(started), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(ended), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(contentResized), name: NSView.frameDidChangeNotification, object: table)
    }

    // AppKit can resize rows several times within a SwiftUI update. Sample
    // the final tail geometry after layout before updating the overlay.
    private func scheduleTailMeasurement() {
        guard !pendingTailMeasurement else { return }
        pendingTailMeasurement = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            pendingTailMeasurement = false
            let reserved = reservedTailHeight > 0
            if hasReservedTail != reserved { hasReservedTail = reserved }
        }
    }

    @objc private func started() {
        liveScrolling = true
        liveFollow.cancel()
    }
    @objc private func ended() { liveScrolling = false }

    @objc private func contentResized() {
        scheduleTailMeasurement()
        guard let table else { return }
        let height = table.frame.height
        let grew = height > lastContentHeight + 0.5
        lastContentHeight = height
        guard !liveScrolling, let clip = table.enclosingScrollView?.contentView,
              !hasWheelInput(in: clip) else { return }
        liveFollow.contentResized(grew: grew)
    }

    @objc private func scrolled() {
        scheduleTailMeasurement()
        guard let table, let clip = table.enclosingScrollView?.contentView else { return }
        let offset = clip.bounds.minY
        guard offset != lastOffsetY else { return }
        let movedDown = offset > lastOffsetY
        lastOffsetY = offset
        let visible = clip.documentVisibleRect
        // AppKit normally invalidates only the newly exposed strip. Redraw the
        // visible document so hosted SwiftUI and Markdown rows move together.
        table.setNeedsDisplay(visible)
        guard table.bounds.height > clip.bounds.height,
              liveScrolling || hasWheelInput(in: clip) else { return }
        // Only a move toward the end returns the reader to the live edge, and
        // only a viewport above the end leaves it. A move up that still ends at
        // the end is AppKit's rubber band springing back, or a clamp after the
        // document shrank: neither is the reader choosing a place, so it must
        // not release or re-pin the live turn.
        let reachedEnd = visible.maxY >= table.bounds.maxY - 1
        guard movedDown || !reachedEnd else { return }
        liveFollow.cancel()
        reportScroll(in: table, visible: visible, atBottom: reachedEnd)
    }

    private func reportScroll(in table: NSTableView, visible: CGRect, atBottom: Bool) {
        let row = table.row(at: CGPoint(x: visible.midX, y: max(0, visible.minY)))
        onUserScroll(max(0, row), atBottom)
    }

    // Legacy wheels have no live-scroll phase. AppKit can retain the last
    // event while a stream grows, so only count recent input over this list.
    private func hasWheelInput(in clip: NSClipView) -> Bool {
        guard let event = NSApp.currentEvent, event.type == .scrollWheel,
              event.window === clip.window,
              ProcessInfo.processInfo.systemUptime - event.timestamp < 0.15 else { return false }
        return clip.bounds.contains(clip.convert(event.locationInWindow, from: nil))
    }

    /// Returns whether the destination reached the end of the transcript.
    func scroll(toRow row: Int) -> Bool {
        guard let table, (0..<table.numberOfRows).contains(row),
              let scroll = table.enclosingScrollView else { return false }
        liveFollow.cancel()
        let clip = scroll.contentView
        var target = clip.bounds
        target.origin.y = table.rect(ofRow: row).minY
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
        return clip.documentVisibleRect.maxY >= table.bounds.maxY - 1
    }

    func scrollWheel(with event: NSEvent) {
        guard let table, let scroll = table.enclosingScrollView else { return }
        let clip = scroll.contentView
        let before = clip.documentVisibleRect
        // A wheel notch over the overlay can arrive without a live-scroll phase.
        // Release the pin before the table can snap a near-bottom offset back.
        if event.scrollingDeltaY > 0, before.minY > 0 {
            liveFollow.cancel()
            reportScroll(in: table, visible: before, atBottom: false)
        }
        scroll.scrollWheel(with: event)
        let after = clip.documentVisibleRect
        // Apply the same rule as a scroll over the transcript itself.
        let reachedEnd = after.maxY >= table.bounds.maxY - 1
        if after.minY != before.minY, after.minY > before.minY || !reachedEnd {
            reportScroll(in: table, visible: after, atBottom: reachedEnd)
        }
    }
}

struct TranscriptScrollReader: NSViewRepresentable {
    let surface: TranscriptScrollSurface

    func makeNSView(context: Context) -> Reader { Reader() }

    func updateNSView(_ view: Reader, context: Context) {
        guard view.surface !== surface else { return }
        view.surface = surface
        view.connect()
    }

    final class Reader: NSView {
        weak var surface: TranscriptScrollSurface?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect()
        }

        func connect() {
            if let table = enclosingScrollView?.documentView as? NSTableView {
                surface?.attach(to: table)
            }
        }
    }
}
#else
import UIKit

/// Gives the native insertion animation time to finish before correcting its
/// destination for self-sizing rows, including a reply that is still growing.
final class TranscriptLiveScroll {
    var isEnabled = false {
        didSet { if !isEnabled { cancel() } }
    }
    var reduceMotion = false
    private var pending: Task<Void, Never>?

    func contentGrew(scroll: @escaping @MainActor (Bool) -> Void) {
        guard isEnabled, pending == nil else { return }
        pending = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 16 : 250))
            guard !Task.isCancelled else { return }
            pending = nil
            scroll(!reduceMotion)
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}

final class TranscriptScrollSurface {
    let liveFollow = TranscriptLiveScroll()
    private let onUserScroll: (Int, Bool) -> Void
    private weak var collection: UICollectionView?
    private var observation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?

    init(onUserScroll: @escaping (Int, Bool) -> Void) {
        self.onUserScroll = onUserScroll
    }

    var reservedTailHeight: CGFloat { collection?.contentInset.bottom ?? 0 }

    struct VisibleMessage {
        let id: String
        let offset: CGFloat
    }

    // The native list keeps the first visible row during paging except inside
    // its near-bottom tolerance. A short upward drag still counts as reading.
    var visibleMessage: VisibleMessage? {
        guard let collection,
              let source = collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>,
              // A row in the middle avoids anchoring to the paging indicator at the top.
              let path = collection.indexPathForItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)),
              let id = source.itemIdentifier(for: path),
              let frame = collection.layoutAttributesForItem(at: path)?.frame else { return nil }
        return VisibleMessage(id: id, offset: frame.minY - collection.contentOffset.y)
    }

    func restore(_ message: VisibleMessage) {
        guard let collection,
              let source = collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>,
              let path = source.indexPath(for: message.id),
              let frame = collection.layoutAttributesForItem(at: path)?.frame else { return }
        let target = frame.minY - message.offset
        guard abs(target - collection.contentOffset.y) > 0.5 else { return }
        collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: target), animated: false)
        collection.layoutIfNeeded()
    }

    func finishInitialLayout() {
        guard let collection else { return }
        collection.layoutIfNeeded()
        // Self-sizing the visible bubbles can leave the last rows below the
        // viewport even after the initial scroll to the estimated bottom.
        guard !collection.isTracking, !collection.isDragging, !collection.isDecelerating,
              collection.numberOfSections > 0 else { return }
        let last = collection.numberOfItems(inSection: 0) - 1
        guard last >= 0 else { return }
        collection.scrollToItem(at: IndexPath(item: last, section: 0), at: .bottom, animated: false)
    }

    func attach(to collection: UICollectionView) {
        guard self.collection !== collection else { return }
        liveFollow.cancel()
        self.collection = collection
        observation = collection.observe(\.contentOffset, options: [.old, .new]) { [weak self] list, change in
            guard change.oldValue?.y != change.newValue?.y else { return }
            MainActor.assumeIsolated {
                guard list.isTracking || list.isDragging || list.isDecelerating else { return }
                self?.liveFollow.cancel()
                let top = list.contentOffset.y + list.adjustedContentInset.top
                let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
                guard end > -list.adjustedContentInset.top else { return }
                let point = CGPoint(x: list.bounds.midX, y: max(0, top + 0.5))
                let row = list.indexPathForItem(at: point)?.item ?? list.indexPathsForVisibleItems.min()?.item
                if let row { self?.onUserScroll(row, list.contentOffset.y >= end - 1) }
            }
        }
        sizeObservation = collection.observe(\.contentSize, options: [.old, .new]) { [weak self] list, change in
            guard let old = change.oldValue, let new = change.newValue, new.height > old.height + 0.5 else { return }
            MainActor.assumeIsolated {
                self?.followMeasuredContent(in: list)
            }
        }
    }

    private func followMeasuredContent(in list: UICollectionView) {
        liveFollow.contentGrew { [weak self, weak list] animated in
            guard let list, !list.isTracking, !list.isDragging, !list.isDecelerating else { return }
            // A self-sizing row can invalidate the destination while UIKit is
            // still animating. Retarget only after that scroll has finished.
            if list.isScrollAnimating {
                self?.followMeasuredContent(in: list)
                return
            }
            let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            guard end > list.contentOffset.y + 0.5 else { return }
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: end), animated: animated)
        }
    }

    func scroll(toRow row: Int) -> Bool {
        guard let collection, collection.numberOfSections > 0,
              (0..<collection.numberOfItems(inSection: 0)).contains(row) else { return false }
        collection.scrollToItem(at: IndexPath(item: row, section: 0), at: .top, animated: false)
        let end = collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height
        return collection.contentOffset.y >= end - 1
    }
}

struct TranscriptScrollReader: UIViewRepresentable {
    let surface: TranscriptScrollSurface

    func makeUIView(context: Context) -> Reader {
        let view = Reader()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Reader, context: Context) {
        guard view.surface !== surface else { return }
        view.surface = surface
        view.connect()
    }

    final class Reader: UIView {
        weak var surface: TranscriptScrollSurface?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            connect()
        }

        func connect() {
            var ancestor = superview
            while let view = ancestor {
                if let collection = view as? UICollectionView {
                    surface?.attach(to: collection)
                    return
                }
                ancestor = view.superview
            }
        }
    }
}
#endif
