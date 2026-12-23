import Foundation
import Testing
@testable import RxCodeSync

struct LiveBrowserTests {
    let session = UUID()
    let tab = UUID()
    let viewer = BrowserSubscription(generation: 1, workspaceID: "workspace", agentID: UUID(), threadID: "chat")

    private func frame(_ number: UInt64, revision: UInt64 = 1,
                       marker: BrowserMarker? = nil) -> BrowserFrame {
        BrowserFrame(sessionID: session, tabID: tab, pageRevision: revision, frameNumber: number,
                     title: "Browser", image: Data([UInt8(number)]),
                     capturedAt: Date(timeIntervalSince1970: 10), marker: marker)
    }

    @Test func capabilityAndActions() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var hub = AgentHubSnapshot()
        let legacy = try decoder.decode(AgentHubSnapshot.self, from: encoder.encode(hub))
        #expect(legacy.supportsLiveBrowser == nil)
        hub.supportsLiveBrowser = true
        let current = try decoder.decode(AgentHubSnapshot.self, from: encoder.encode(hub))
        #expect(current.supportsLiveBrowser == true)
        for action in [BrowserFeedRequest.Action.start, .keepAlive, .acknowledge(8), .stop] {
            let request = BrowserFeedRequest(viewer, action)
            let data = try encoder.encode(Payload.browserFeedRequest(request))
            guard case .browserFeedRequest(let decoded) = try decoder.decode(Payload.self, from: data) else {
                Issue.record("Missing browser control")
                return
            }
            #expect(decoded == request)
        }
    }

    @Test func droppedOutOfOrderAndReconnectedFrames() {
        var receiver = BrowserFrameReceiver(subscriptionID: viewer.id)
        func accept(_ update: BrowserFeedUpdate) -> Bool { receiver.accept(update) }
        let click = BrowserMarker(x: 0.1, y: 0.5, kind: .click)
        func update(_ frame: BrowserFrame) -> BrowserFeedUpdate { .init(subscriptionID: viewer.id, frame: frame) }
        #expect(accept(update(frame(1, marker: click))))
        #expect(receiver.latest?.marker == click)
        #expect(accept(update(frame(3))))
        #expect(!accept(update(frame(2, marker: click))))
        #expect(receiver.latest?.marker == nil)
        #expect(accept(update(frame(4, revision: 2))))
        #expect(!accept(update(frame(5, revision: 1, marker: click))))
        let wrongTab = BrowserFrame(sessionID: session, tabID: UUID(), pageRevision: 2, frameNumber: 6,
                                    title: "Another tab", image: Data([1]))
        #expect(!accept(update(wrongTab)))
        #expect(receiver.latest?.frameNumber == 4)
        let freshID = UUID()
        receiver = BrowserFrameReceiver(subscriptionID: freshID)
        #expect(!accept(update(frame(10, marker: click))))
        #expect(receiver.latest == nil)
        #expect(accept(.init(subscriptionID: freshID, frame: frame(11))))
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func pendingFrameAndMarkerAreReplacedTogether() async throws {
        let source = AsyncStream<BrowserFrame>.makeStream()
        let output = AsyncStream<BrowserFeedUpdate>.makeStream()
        var received = output.stream.makeAsyncIterator()
        let sender = BrowserFeedSender(subscription: viewer, frames: source.stream) {
            output.continuation.yield($0)
        } ended: {
            output.continuation.finish()
        }
        defer { sender.stop() }
        source.continuation.yield(frame(1))
        let first = await received.next()
        #expect(first?.frame?.frameNumber == 1)
        source.continuation.yield(frame(2, marker: .init(x: 0.2, y: 0.4, kind: .scrollDown)))
        source.continuation.yield(frame(3))
        // Wait for the producer to consume both pending frames.
        try await Task.sleep(for: .milliseconds(80))
        sender.acknowledge(0)
        sender.acknowledge(1)
        let next = await received.next()
        #expect(next?.frame?.frameNumber == 3)
        #expect(next?.frame?.marker == nil)
        source.continuation.finish()
        #expect(await received.next() == nil)
    }
}
