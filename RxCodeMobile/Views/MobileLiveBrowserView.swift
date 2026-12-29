import ImageIO
import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import UniformTypeIdentifiers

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

/// Linux shares a read-only viewport from the active turn. The Mac subscription
/// and any matching profile on another host are independent of this feed.
struct MobileRuntimeLiveBrowser: View {
    let contact: RemoteAgentContact
    let runID: UUID?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var snapshot: MobileLiveBrowser.Snapshot?
    @State private var paused = false
    @State private var disconnected = false

    private var connected: Bool { contact.supportsLiveBrowser && scenePhase == .active }
    private var watching: UUID? { connected && !paused ? runID : nil }
    private var current: MobileLiveBrowser.Snapshot? {
        connected && snapshot?.frame.sessionID == runID ? snapshot : nil
    }

    private var status: MobileLiveBrowser.Status {
        if paused { return .paused }
        if !connected || disconnected { return .disconnected }
        return current == nil ? .connecting : .live
    }

    var body: some View {
        MobileLiveBrowserContent(
            snapshot: current, status: status, waitingForTab: current == nil,
            togglePause: { MobileHaptics.buttonTap(); paused.toggle() },
            close: { MobileHaptics.buttonTap(); dismiss() }, runtimeName: contact.machineName
        )
        .task(id: watching) {
            disconnected = false
            if !paused || !connected { snapshot = nil }
            guard let watching else { return }
            await watch(watching)
        }
    }

    private func watch(_ id: UUID) async {
        var revision: String?
        var index: UInt64 = 0
        while !Task.isCancelled {
            do {
                let update = try await contact.browserFrame(for: id, after: revision)
                try Task.checkCancellation()
                if update.revision == nil {
                    snapshot = nil
                } else if update.revision != revision {
                    guard let bytes = update.image else { throw URLError(.badServerResponse) }
                    let image = try await Self.decode(bytes)
                    try Task.checkCancellation()
                    index += 1
                    let frame = BrowserFrame(sessionID: id, tabID: id, pageRevision: index, frameNumber: index,
                                             title: contact.name, image: bytes)
                    snapshot = .init(frame: frame, image: image)
                }
                revision = update.revision
                disconnected = false
            } catch {
                guard !Task.isCancelled else { return }
                snapshot = nil
                revision = nil
                disconnected = true
            }
            try? await Task.sleep(for: .seconds(disconnected ? 3 : 1))
        }
    }

    @concurrent static func decode(_ bytes: Data) async throws -> UIImage {
        guard bytes.count <= RuntimeFileMetadata.maximumChunk,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(height),
              let frame = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw URLError(.cannotDecodeContentData)
        }
        return UIImage(cgImage: frame)
    }
}

struct MobileLiveBrowserContent: View {
    let snapshot: MobileLiveBrowser.Snapshot?
    let status: MobileLiveBrowser.Status
    let waitingForTab: Bool
    let togglePause: () -> Void
    let close: () -> Void
    var runtimeName: String?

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
                                   description: runtimeName == nil
                                   ? Text("The page will appear when the agent opens its browser.")
                                   : Text("The page will appear when this agent shares a browser screenshot during a run."))
        case .connecting, .live:
            if let runtimeName { ProgressView("Connecting to \(runtimeName)…") }
            else { ProgressView("Connecting to Mac…") }
        case .paused: ContentUnavailableView("Paused", systemImage: "pause.circle")
        case .disconnected:
            ContentUnavailableView("Disconnected", systemImage: "wifi.slash",
                                   description: runtimeName.map { Text("Live Browser will reconnect when \($0) is available.") }
                                   ?? Text("Live Browser will reconnect when your Mac is available."))
        }
    }
}
