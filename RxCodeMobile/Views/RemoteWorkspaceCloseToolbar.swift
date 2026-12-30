import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension EnvironmentValues {
    @Entry var closeRemoteWorkspace: (@MainActor () -> Void)?
    @Entry var viewMacScreen: (@MainActor () -> Void)?
}

struct RemoteWorkspaceCloseToolbar: ToolbarContent {
    /// Pushed screens keep the button on open Duo and iPad, where the workspace
    /// has room for it. Compact iPhones close from the root of each tab.
    var regularWidthOnly = false
    @Environment(\.workspaceReconnecting) private var reconnecting
    @Environment(\.closeRemoteWorkspace) private var closeRemoteWorkspace
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.viewMacScreen) private var viewMacScreen

    var body: some ToolbarContent {
        if let closeRemoteWorkspace, !regularWidthOnly || sizeClass != .compact || reconnecting {
            ToolbarItem(placement: .topBarTrailing) {
                if !reconnecting, state.isPaired, let viewMacScreen {
                    Menu {
                        Section(state.activePairedDesktop?.displayName ?? "Mac") {
                            Button("View Mac Screen", systemImage: "rectangle.on.rectangle") {
                                MobileHaptics.buttonTap()
                                viewMacScreen()
                            }
                            .accessibilityIdentifier("workspace-view-mac-screen")
                            Button("Close Workspace", systemImage: "xmark") {
                                MobileHaptics.buttonTap()
                                closeRemoteWorkspace()
                            }
                            .accessibilityIdentifier("close-remote-workspace")
                        }
                    } label: {
                        Label("Mac Actions", systemImage: "desktopcomputer")
                    }
                    .stableMenu(for: state.pairedDesktopPubkey, state.activePairedDesktop?.displayName)
                    .accessibilityIdentifier("workspace-mac-actions")
                } else {
                    Button("Close", systemImage: "xmark") {
                        MobileHaptics.buttonTap()
                        closeRemoteWorkspace()
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("close-remote-workspace")
                }
            }
        }
    }
}
