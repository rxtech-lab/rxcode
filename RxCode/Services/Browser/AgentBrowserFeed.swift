import AppKit
import RxCodeCore
import RxCodeSync
import WebKit

extension AppState {
    func browserFrames(for threadID: String) -> AsyncStream<BrowserFrame> {
        guard let session = agentBrowsers[resolveCurrentSessionId(threadID)] else {
            return AsyncStream { $0.finish() }
        }
        return session.feed.subscribe(to: session)
    }
}

/// The Mac agent tab and paired viewers consume identical, self-contained frames.
/// Only the action path can publish a marker. Ordinary captures that crossed an
/// action, a navigation, or a new subscription are discarded.
@MainActor @Observable
final class AgentBrowserFeed {
    private(set) var markedFrame: BrowserFrame?
    @ObservationIgnored private var viewers: [UUID: AsyncStream<BrowserFrame>.Continuation] = [:]
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var sequence: UInt64 = 0
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var acting = false
    @ObservationIgnored private var lastCapture = Date.distantPast
    @ObservationIgnored private var lastAction = Date.distantPast
    @ObservationIgnored private var refresh = true

    var hasViewers: Bool { !viewers.isEmpty }

    func subscribe(to session: AgentBrowserSession) -> AsyncStream<BrowserFrame> {
        let id = UUID()
        let (stream, sink) = AsyncStream<BrowserFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !session.ended else { sink.finish(); return stream }
        viewers[id] = sink
        sink.onTermination = { [weak self, weak session] _ in
            Task { @MainActor in
                guard let self, let session else { return }
                self.viewers[id] = nil
                if !self.hasViewers { self.stop(session.tab) }
            }
        }
        refresh = true
        session.tab.chromeController?.setViewer(true)
        if loop == nil {
            loop = Task { [weak session, weak self] in
                while !Task.isCancelled {
                    guard let session, let self, !session.ended, self.hasViewers else { return }
                    await self.update(session)
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
        return stream
    }

    func stop(_ tab: WorkspaceBrowserTab) {
        loop?.cancel()
        loop = nil
        tab.chromeController?.setViewer(false)
        for viewer in viewers.values { viewer.finish() }
        viewers.removeAll()
        invalidatePage()
    }

    func invalidatePage() {
        generation += 1
        markedFrame = nil
        refresh = true
    }

    func beginAction() {
        generation += 1
        markedFrame = nil
        acting = true
    }

    func finishAction() { acting = false }

    func confirm(_ value: JSONValue, selector: String, revision: UInt64, session: AgentBrowserSession) async {
        guard (hasViewers || session.tab.webView.window != nil || session.tab.chromeController?.onFrame != nil),
              let x = value["x"]?.numberValue, let y = value["y"]?.numberValue,
              let key = value["key"]?.stringValue, session.revision == revision else { return }
        let kind: BrowserMarker.Kind
        if value["clicked"] != nil {
            kind = .click
        } else {
            let dx = value["deltaX"]?.numberValue ?? 0, dy = value["deltaY"]?.numberValue ?? 0
            guard dx != 0 || dy != 0 else { return }
            kind = abs(dx) > abs(dy) ? (dx > 0 ? .scrollRight : .scrollLeft) : (dy > 0 ? .scrollDown : .scrollUp)
        }
        let epoch = generation
        let tab = session.tab
        func matches() async throws -> Bool {
            try session.validate()
            guard session.revision == revision, epoch == generation, !tab.isLoading else { return false }
            let check = try await tab.inspectPage("confirm", selector: selector, text: key, access: session)
            return check["confirmed"]?.boolValue == true
        }
        do {
            guard try await matches() else { return }
            let capturedAt = Date()
            let image = try await session.snapshot()
            guard try await matches(), let jpeg = await Self.jpeg(image),
                  !session.ended, session.revision == revision, epoch == generation else { return }
            lastAction = .now
            publish(session, jpeg, capturedAt, marker: BrowserMarker(x: x, y: y, kind: kind))
        } catch {
            // A completed action must not be retried because its marker went stale.
            refresh = true
        }
    }

    private func update(_ session: AgentBrowserSession) async {
        guard !acting, (try? session.validate()) != nil else { return }
        let epoch = generation
        let fresh = refresh
        if !fresh && Date().timeIntervalSince(lastAction) < 0.8 { return }
        let capturedAt: Date
        let image: CGImage
        do {
            if let chrome = session.tab.chromeController, !fresh {
                if let date = chrome.latestFrameDate, date > lastCapture, let frame = chrome.latestFrame {
                    image = frame
                    capturedAt = date
                } else {
                    guard Date().timeIntervalSince(lastCapture) > 2 else { return }
                    capturedAt = Date()
                    image = try await session.snapshot()
                }
            } else {
                capturedAt = Date()
                image = try await session.snapshot()
            }
            guard let jpeg = await Self.jpeg(image), generation == epoch, !Task.isCancelled,
                  !session.ended, !acting, hasViewers else { return }
            publish(session, jpeg, capturedAt)
        } catch {
            if !Task.isCancelled { refresh = true }
        }
    }

    private func publish(_ session: AgentBrowserSession, _ image: Data, _ capturedAt: Date, marker: BrowserMarker? = nil) {
        sequence += 1
        lastCapture = capturedAt
        refresh = false
        let frame = BrowserFrame(sessionID: session.id, tabID: session.tab.id, pageRevision: session.revision,
                                 frameNumber: sequence, title: session.tab.title, image: image,
                                 capturedAt: capturedAt, marker: marker)
        markedFrame = marker == nil ? nil : frame
        for sink in viewers.values { sink.yield(frame) }
        if marker != nil {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(850))
                if self?.markedFrame?.frameNumber == frame.frameNumber { self?.markedFrame = nil }
            }
        }
    }

    nonisolated private static func jpeg(_ image: CGImage) async -> Data? {
        await Task.detached(priority: .utility) {
            let scale = min(1, 1280 / Double(max(image.width, image.height)))
            let width = Int(Double(image.width) * scale), height = Int(Double(image.height) * scale)
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let resized = context.makeImage() else { return nil }
            return NSBitmapImageRep(cgImage: resized).representation(using: .jpeg, properties: [.compressionFactor: 0.75])
        }.value
    }
}

extension AgentBrowserSession {
    func snapshot() async throws -> CGImage {
        try validate()
        let image: NSImage?
        if let chrome = tab.chromeController {
            image = try await chrome.takeSnapshot(permit: permit)
        } else {
            // WebKit can suspend a windowless page between captures. An isolated
            // no-op wakes its content process before takeSnapshot waits for paint.
            if tab.webView.window?.occlusionState.contains(.visible) != true || tab.webView.isHiddenOrHasHiddenAncestor {
                _ = try await tab.webView.callAsyncJavaScript("return 0", arguments: [:], in: nil, contentWorld: .defaultClient)
                try validate()
            }
            let config = WKSnapshotConfiguration()
            config.rect = tab.webView.bounds
            config.snapshotWidth = NSNumber(value: min(1280, tab.webView.bounds.width))
            image = try await tab.webView.takeSnapshot(configuration: config)
        }
        try validate()
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw IDEToolError.handlerFailed("The tab has no screenshot yet. Wait for it to load and retry.")
        }
        return cg
    }
}
