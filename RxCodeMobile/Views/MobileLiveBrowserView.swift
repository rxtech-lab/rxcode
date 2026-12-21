import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileLiveBrowserView: View {
    let agentID: UUID
    let threadID: String
    let workspaceID: String

    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewer = MobileLiveBrowser()

    // A direct link can outlive the relay. A path change always starts a
    // fresh subscription so a delayed relay frame cannot restore its cursor.
    private var route: ConnectionPathKind? {
        guard state.isPaired, scenePhase == .active else { return nil }
        switch state.activeConnectionRoute {
        case .lan: return .directLAN
        case .directInternet: return .directWAN
        case .relay where !state.desktopTaskUnavailable: return .relay
        default: return nil
        }
    }

    // A relay can stay connected while the Mac goes offline. In that case
    // there is no new socket event to clear the unavailable flag.
    private var waitingForMac: Bool {
        guard scenePhase == .active, state.isPaired, viewer.status != .paused,
              state.desktopTaskUnavailable, case .relay = state.activeConnectionRoute else { return false }
        return true
    }

    var body: some View {
        MobileLiveBrowserContent(
            snapshot: viewer.snapshot, status: viewer.status,
            waitingForTab: viewer.waitingForTab, togglePause: {
                MobileHaptics.buttonTap()
                if viewer.status == .paused { connect() }
                else { viewer.stop(state: state, status: .paused) }
            }, close: {
                MobileHaptics.buttonTap()
                dismiss()
            }
        )
        .onChange(of: route, initial: true) {
            if viewer.status != .paused { connect() }
        }
        .task(id: waitingForMac) {
            while !Task.isCancelled, waitingForMac {
                await state.refreshFromDesktop(reason: "live_browser_reconnect")
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onDisappear { viewer.stop(state: state, status: .disconnected) }
    }

    private func connect() {
        guard route != nil else {
            viewer.stop(state: state, status: .disconnected)
            return
        }
        viewer.watch(state: state, agentID: agentID, threadID: threadID, workspaceID: workspaceID)
    }
}

struct MobileLiveBrowserContent: View {
    let snapshot: MobileLiveBrowser.Snapshot?
    let status: MobileLiveBrowser.Status
    let waitingForTab: Bool
    let togglePause: () -> Void
    let close: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if let snapshot {
                    Image(uiImage: snapshot.image)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel(snapshot.frame.title)
                        .overlay {
                            if status == .live, let marker = snapshot.frame.marker {
                                AgentBrowserMarkerView(marker).id(snapshot.frame.frameNumber)
                            }
                        }
                } else {
                    emptyState
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Label {
                        Text(LocalizedStringKey(status.rawValue))
                    } icon: {
                        Circle().fill(status == .live ? Color.green : .secondary).frame(width: 9, height: 9)
                    }
                    .fontWeight(.medium)
                    Spacer()
                    if let snapshot {
                        Text("Updated \(snapshot.frame.capturedAt.formatted(date: .omitted, time: .standard))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .font(.subheadline)
                .padding()
                .background(.bar)
            }
            .navigationTitle("Live Browser")
            .navigationSubtitle(snapshot?.frame.title ?? String(localized: "Read-only"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark", action: close)
                }
                ToolbarItem(placement: .primaryAction) {
                    if status == .paused {
                        Button("Resume", systemImage: "play.fill", action: togglePause)
                    } else {
                        Button("Pause", systemImage: "pause.fill", action: togglePause)
                    }
                }
            }
        }
        .accessibilityIdentifier("agent-live-browser-view")
    }

    @ViewBuilder
    private var emptyState: some View {
        switch status {
        case .connecting where waitingForTab:
            ContentUnavailableView("Waiting for a Tab", systemImage: "safari",
                                   description: Text("The page will appear when the agent opens its browser."))
        case .connecting, .live: ProgressView("Connecting to Mac…")
        case .paused: ContentUnavailableView("Paused", systemImage: "pause.circle")
        case .disconnected:
            ContentUnavailableView("Disconnected", systemImage: "wifi.slash",
                                   description: Text("Live Browser will reconnect when your Mac is available."))
        }
    }
}
