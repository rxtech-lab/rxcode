import RxMobilePairing
import RxCodeChatKit
import RxMobilePairingUI
import SwiftUI

/// Compact pill showing whether the phone reaches the Mac over the LAN, a
/// direct internet link, or the relay. Tapping it explains the route.
struct MobileConnectionPathBadge: View {
    @EnvironmentObject private var state: MobileAppState

    @State private var showRelay = false

    var body: some View {
        let route = state.activeConnectionRoute
        if case .relay = route {
            Button {
                MobileHaptics.buttonTap()
                showRelay = true
            } label: {
                Label(route.title, systemImage: route.systemImage)
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.tint(for: route))
            }
            .accessibilityLabel("Connection: Relay")
            .accessibilityHint("Shows the relay region and latency check")
            .accessibilityIdentifier("connection-path-badge")
            .popover(isPresented: $showRelay) {
                VStack(alignment: .leading, spacing: 0) {
                    ConnectionPathDetailView(route: route, desktopName: state.activePairedDesktop?.displayName)
                    RelayStatusLabel(endpoint: state.relayURL)
                        .id(state.relayURL)
                        .font(.footnote)
                        .padding([.horizontal, .bottom])
                }
                .frame(idealWidth: 310, maxWidth: 340)
                .presentationCompactAdaptation(.popover)
            }
        } else {
            directBadge
        }
    }

    private var directBadge: some View {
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
