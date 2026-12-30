import Foundation
import RxCodeSync
import RxMobilePairing

typealias MobileConnectionRoute = BridgeConnectionRoute

extension MobileAppState {
    /// The route to the active paired Mac. A direct link carries traffic even
    /// while the relay socket reconnects, so it wins over the relay state.
    var activeConnectionRoute: MobileConnectionRoute {
        BridgeConnectionRoute.resolve(
            path: activePathByDesktop[pairedDesktopPubkey] ?? .relay,
            rttMillis: directRTTByDesktop[pairedDesktopPubkey] ?? nil,
            connectionState: connectionState,
            relayHost: relayURL.host,
            suspendedForBackground: relaySuspendedForBackground
        )
    }

    /// A thread snapshot can still be in flight after the connection recovers.
    var isDesktopReachable: Bool {
        guard isPaired else { return false }
        switch activeConnectionRoute {
        case .lan, .directInternet: return true
        case .relay: return !desktopTaskUnavailable
        case .connecting, .offline: return false
        }
    }

    /// Forget every direct-path state.
    func resetConnectionPaths() {
        if !activePathByDesktop.isEmpty { activePathByDesktop = [:] }
        if !directRTTByDesktop.isEmpty { directRTTByDesktop = [:] }
    }
}
