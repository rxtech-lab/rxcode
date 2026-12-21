import Foundation
import RxCodeCore
import RxCodeSync

extension MobileSyncService {
    func stopBrowserFeeds() {
        for viewer in browserViewers.values { viewer.stop() }
        browserViewers.removeAll()
    }

    func stopBrowserFeed(for peer: String) {
        browserViewers.removeValue(forKey: peer)?.stop()
    }

    func handleBrowserFeed(_ request: BrowserFeedRequest, from peer: String, in state: AppState) {
        guard isPairedPeer(peer) else { return }
        let subscription = request.subscription
        switch request.action {
        case .stop:
            // Tombstone a cancelled start even if its stop arrived first.
            guard subscription.generation >= (browserGenerations[peer] ?? 0) else { return }
            browserGenerations[peer] = subscription.generation
            stopBrowserFeed(for: peer)
        case .acknowledge(let number):
            guard let viewer = browserViewers[peer], viewer.subscription == subscription else { return }
            viewer.acknowledge(number)
        case .keepAlive:
            guard let viewer = browserViewers[peer], viewer.subscription == subscription else { return }
            guard state.canViewBrowser(subscription) else {
                stopBrowserFeed(for: peer)
                return
            }
            viewer.renew()
        case .start:
            guard subscription.generation > (browserGenerations[peer] ?? 0) else { return }
            browserGenerations[peer] = subscription.generation
            stopBrowserFeed(for: peer)
            guard state.canViewBrowser(subscription) else { return }
            let frames = state.browserFrames(for: state.resolveCurrentSessionId(subscription.threadID))
            browserViewers[peer] = BrowserFeedSender(subscription: subscription, frames: frames) { [weak self, weak state] update in
                guard let self, isPairedPeer(peer), let viewer = browserViewers[peer],
                      viewer.subscription == subscription, let frame = update.frame else { return }
                // The tab may have navigated or closed while this image was
                // waiting behind the previous frame's acknowledgement.
                guard let state, let current = state.agentBrowsers[state.resolveCurrentSessionId(subscription.threadID)],
                      current.id == frame.sessionID, current.tab.id == frame.tabID,
                      !current.ended, current.revision == frame.pageRevision else {
                    viewer.acknowledge(frame.frameNumber)
                    return
                }
                await send(.browserFeedUpdate(update), toHex: peer)
            } ended: { [weak self] in
                guard let self, browserViewers[peer]?.subscription == subscription else { return }
                browserViewers.removeValue(forKey: peer)
                Task {
                    guard self.isPairedPeer(peer) else { return }
                    await self.send(.browserFeedUpdate(.init(subscriptionID: subscription.id, frame: nil)), toHex: peer)
                }
            }
        }
    }
}

private extension AppState {
    func canViewBrowser(_ subscription: BrowserSubscription) -> Bool {
        guard !mobileSyncObservers.isEmpty, activeWorkspace.id == subscription.workspaceID,
              let agent = agentProfile(id: subscription.agentID),
              let conversation = agentConversationSummary(agent) else { return false }
        return resolveCurrentSessionId(conversation.id) == resolveCurrentSessionId(subscription.threadID)
    }
}
