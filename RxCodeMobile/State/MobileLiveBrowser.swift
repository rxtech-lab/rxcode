import RxCodeSync
import SwiftUI
import UIKit

@MainActor @Observable
final class MobileLiveBrowser {
    enum Status: String {
        case connecting = "Connecting"
        case live = "Live"
        case paused = "Paused"
        case disconnected = "Disconnected"
    }

    struct Snapshot {
        let frame: BrowserFrame
        let image: UIImage
    }

    private(set) var snapshot: Snapshot?
    private(set) var status = Status.connecting
    private(set) var waitingForTab = false
    @ObservationIgnored private var subscription: BrowserSubscription?
    @ObservationIgnored private var receiver: BrowserFrameReceiver?
    @ObservationIgnored private var peer = ""
    @ObservationIgnored private var lastResponse = ContinuousClock.now
    @ObservationIgnored private var keepAlive: Task<Void, Never>?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var decode: Task<Void, Never>?
    @ObservationIgnored private static var generation: UInt64 = 0

    func watch(state: MobileAppState, agentID: UUID, threadID: String, workspaceID: String) {
        stop(state: state, status: .connecting)
        // A second iPad scene can open another thread on the same Mac.
        // Pause the previous viewer before replacing its inbound handler.
        state.browserViewer?.stop(state: state, status: .paused)
        peer = state.pairedDesktopPubkey
        state.browserViewer = self
        keepAlive = Task { [weak self, weak state] in
            while !Task.isCancelled {
                guard let self, let state, state.browserViewer === self,
                      state.isPaired, state.pairedDesktopPubkey == peer else { return }

                if subscription != nil, lastResponse.duration(to: .now) >= .seconds(9) {
                    unsubscribe(state)
                    status = .disconnected
                    Task { [client = state.client, peer] in await client.fallBackToRelay(forPeer: peer) }
                }
                let command: BrowserFeedRequest
                if let subscription {
                    command = .init(subscription, .keepAlive)
                } else {
                    Self.generation = max(Self.generation + 1, UInt64(Date.now.timeIntervalSince1970 * 1_000_000))
                    let next = BrowserSubscription(generation: Self.generation, workspaceID: workspaceID,
                                                   agentID: agentID, threadID: threadID)
                    subscription = next
                    receiver = .init(subscriptionID: next.id)
                    lastResponse = .now
                    command = .init(next, .start)
                }
                request?.cancel()
                request = Task { [client = state.client, peer] in
                    guard !Task.isCancelled else { return }
                    try? await client.send(.browserFeedRequest(command), toHex: peer)
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func unsubscribe(_ state: MobileAppState) {
        request?.cancel()
        request = nil
        decode?.cancel()
        decode = nil
        if let subscription {
            Task { [client = state.client, peer] in
                try? await client.send(.browserFeedRequest(.init(subscription, .stop)), toHex: peer)
            }
        }
        subscription = nil
        receiver = nil
    }

    func stop(state: MobileAppState, status: Status) {
        keepAlive?.cancel()
        keepAlive = nil
        unsubscribe(state)
        if state.browserViewer === self { state.browserViewer = nil }
        waitingForTab = false
        self.status = status
    }

    func receive(_ update: BrowserFeedUpdate, state: MobileAppState) {
        guard let subscription, update.subscriptionID == subscription.id,
              state.pairedDesktopPubkey == peer else { return }
        guard let frame = update.frame else {
            // A viewer can open before the agent has opened a browser. Retry
            // until its first image, then stop following when that tab ends.
            if snapshot == nil {
                unsubscribe(state)
                status = .connecting
                waitingForTab = true
            } else {
                stop(state: state, status: .paused)
            }
            return
        }
        guard receiver?.accept(update) == true else { return }
        decode?.cancel()
        decode = Task { [weak self, client = state.client, peer] in
            guard let source = UIImage(data: frame.image) else { return }
            let image = await source.byPreparingForDisplay() ?? source
            guard !Task.isCancelled, let self, self.subscription == subscription,
                  receiver?.latest?.frameNumber == frame.frameNumber else { return }
            snapshot = Snapshot(frame: frame, image: image)
            waitingForTab = false
            lastResponse = .now
            status = .live
            try? await client.send(.browserFeedRequest(.init(subscription, .acknowledge(frame.frameNumber))), toHex: peer)
        }
    }
}
