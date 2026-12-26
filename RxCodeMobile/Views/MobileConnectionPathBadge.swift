import RxMobilePairing
import RxMobilePairingUI
import SwiftUI

/// Compact pill showing whether the phone reaches the Mac over the LAN, a
/// direct internet link, or the relay. Tapping it explains the route.
struct MobileConnectionPathBadge: View {
    @EnvironmentObject private var state: MobileAppState

    var body: some View {
        ConnectionPathBadge(
            route: state.activeConnectionRoute,
            desktopName: state.activePairedDesktop?.displayName,
            onTap: MobileHaptics.buttonTap
        )
    }

    static func tint(for route: MobileConnectionRoute) -> Color {
        ConnectionPathBadge.tint(for: route)
    }
}
