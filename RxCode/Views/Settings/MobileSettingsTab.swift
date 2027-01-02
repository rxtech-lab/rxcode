import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileSettingsTab: View {
    @Environment(ContainersModel.self) private var containers: ContainersModel?
    @Environment(KubernetesModel.self) private var kubernetes: KubernetesModel?
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var sync = MobileSyncService.shared
    var catalog = RelayPresetCatalog.shared
    @State private var showPairingSheet = false
    @State private var showAddRelaySheet = false
    @State private var testNotificationDeviceID: String?
    @State private var copiedTokenDeviceID: String?
    @State private var testNotificationAlert: TestNotificationAlert?
    @State private var deviceBeingRenamed: PairedDevice?
    @State private var renameText: String = ""
    @State private var relayToEdit: SavedRelayServer?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ExecutionMachines(setup: { done in
                    AnyView(RuntimeSSHSetup(done: done) { arguments, onExit in
                        AnyView(EmbeddedTerminalView(executable: "/usr/bin/ssh", arguments: arguments, onProcessTerminated: onExit)
                            .frame(minWidth: 700, minHeight: 500, maxHeight: .infinity))
                    })
                }, openTerminal: { machine, arguments, disconnect in
                    RuntimeTerminalWindow.open(machine: machine, arguments: arguments, disconnect: disconnect)
                }, openDocker: containers.map { model in
                    { machineID in
                        model.selectTarget(.remote(machineID))
                        openWindow(id: ContainersWindow.id)
                    }
                }, openKubernetes: kubernetes.map { model in
                    { machineID in
                        model.selectTarget(.remote(machineID))
                        openWindow(id: KubernetesWindow.id)
                    }
                })
                pairedSection
                MobileAvailabilitySection(sync: sync)
                relaySection
            }
            .padding(20)
        }
        .task {
            await catalog.refresh()
        }
        .sheet(isPresented: $showPairingSheet) {
            PairingSheet(sync: sync, catalog: catalog)
        }
        .sheet(isPresented: $showAddRelaySheet) {
            RelayServerEditorSheet(sync: sync, catalog: catalog, existingServer: nil)
        }
        .sheet(item: $relayToEdit) { server in
            RelayServerEditorSheet(sync: sync, catalog: catalog, existingServer: server)
        }
        .alert(item: $testNotificationAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .alert(
            "Rename Device",
            isPresented: Binding(
                get: { deviceBeingRenamed != nil },
                set: { if !$0 { deviceBeingRenamed = nil } }
            )
        ) {
            TextField("Device name", text: $renameText)
            Button("Cancel", role: .cancel) {
                deviceBeingRenamed = nil
            }
            Button("Save") {
                if let device = deviceBeingRenamed {
                    sync.renameDevice(device, to: renameText)
                }
                deviceBeingRenamed = nil
            }
        } message: {
            Text("Enter a new name for this device.")
        }
    }

    private var pairButton: some View {
        Button {
            showPairingSheet = true
        } label: {
            Label("Pair new device", systemImage: "qrcode")
        }
        .buttonStyle(.borderedProminent)
    }

    private var relaySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Relay servers")
                    .font(.headline)
                Spacer()
                Button {
                    showAddRelaySheet = true
                } label: {
                    Label("Add server", systemImage: "plus.circle.fill")
                }
                .controlSize(.small)
            }
            VStack(spacing: 8) {
                ForEach(sync.savedRelayServers) { server in
                    relayServerRow(server)
                }

                if sync.savedRelayServers.isEmpty {
                    Label("No relay servers", systemImage: "antenna.radiowaves.left.and.right.slash")
                }
            }
        }
    }

    private func relayServerRow(_ server: SavedRelayServer) -> some View {
        let connectionState = sync.relayConnectionStates[server.id] ?? .disconnected
        let isConnected = connectionState == .connected
        return HStack {
            // Connection status indicator
            connectionStatusIcon(for: connectionState)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(server.name)
                        .fontWeight(.medium)
                    if !server.isEnabled {
                        Text("Disabled")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.2), in: Capsule())
                    }
                }
                HStack(spacing: 4) {
                    Text(server.displayHost ?? server.url)
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(.secondary)
                    Text("•")
                        .foregroundStyle(.secondary)
                    connectionStatusText(for: connectionState)
                        .font(.caption)
                }
                if server.isEnabled, isConnected, let url = URL(string: server.url) {
                    RelayStatusLabel(endpoint: url)
                        .id(url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()

            // Toggle enabled state
            Toggle("Enable \(server.name)", isOn: Binding(
                get: { server.isEnabled },
                set: { newValue in
                    var updated = server
                    updated.isEnabled = newValue
                    sync.updateRelayServer(updated)
                    if newValue {
                        Task { await sync.startRelayServer(updated) }
                    } else {
                        Task { await sync.stopRelayServer(updated) }
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            Button {
                relayToEdit = server
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            Button(role: .destructive) {
                Task {
                    await sync.stopRelayServer(server)
                    sync.removeRelayServer(server)
                }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(10)
        .background(isConnected ? ClaudeTheme.statusSuccess.opacity(0.1) : ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func connectionStatusIcon(for state: RelayClient.ConnectionState) -> some View {
        switch state {
        case .disconnected:
            Image(systemName: "circle.slash")
                .foregroundStyle(.secondary)
        case .connecting:
            ProgressView()
                .controlSize(.small)
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(ClaudeTheme.statusSuccess)
        case .reconnecting:
            Image(systemName: "arrow.clockwise.circle")
                .foregroundStyle(ClaudeTheme.statusWarning)
        }
    }

    @ViewBuilder
    private func connectionStatusText(for state: RelayClient.ConnectionState) -> some View {
        switch state {
        case .disconnected:
            Text("Disconnected")
                .foregroundStyle(.secondary)
        case .connecting:
            Text("Connecting…")
                .foregroundStyle(ClaudeTheme.statusWarning)
        case .connected:
            Text("Connected")
                .foregroundStyle(ClaudeTheme.statusSuccess)
        case .reconnecting(let seconds):
            Text("Reconnecting in \(seconds)s")
                .foregroundStyle(ClaudeTheme.statusWarning)
        }
    }

    private var pairedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(sync.pairedDevices.isEmpty ? "Connect your phone or tablet" : "Paired devices")
                    .font(.headline)
                Spacer()
                pairButton
            }
            ForEach(sync.pairedDevices) { device in
                pairedRow(device)
            }
        }
    }

    private func pairedRow(_ device: PairedDevice) -> some View {
        HStack {
            Image(systemName: Self.deviceIconName(for: device))
                .font(.title2)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.displayName)
                        .fontWeight(.medium)
                    onlineStatePill(for: device)
                    pathPill(for: device)
                }
                HStack(spacing: 6) {
                    if let token = MobileSyncService.pushToken(for: device), !token.isEmpty {
                        Label("Notifications", systemImage: "bell.fill")
                            .font(.caption)
                            .foregroundStyle(ClaudeTheme.statusSuccess)
                    } else {
                        Label("In-app only", systemImage: "bell.slash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let lastSeen = device.lastSeen {
                        Text("• last seen \(lastSeen.formatted(.relative(presentation: .named)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            testNotificationButton(for: device)
            Menu {
                copyTokenButton(for: device)
                if let relay = device.relayDisplayName { Text(relay) }
            } label: {
                Label("Device details", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Button {
                renameText = device.displayName
                deviceBeingRenamed = device
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Rename device")
            Button(role: .destructive) {
                Task { await sync.unpair(device) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func onlineStatePill(for device: PairedDevice) -> some View {
        switch device.onlineState {
        case .online:
            Label("Online", systemImage: "circle.fill")
                .font(.caption2)
                .foregroundStyle(ClaudeTheme.statusSuccess)
                .labelStyle(.titleAndIcon)
        case .offline:
            Label("Offline", systemImage: "circle.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
        case .unknown:
            EmptyView()
        }
    }

    @ViewBuilder
    private func pathPill(for device: PairedDevice) -> some View {
        if device.activePath != .relay {
            Label("Direct", systemImage: "bolt.horizontal.fill")
                .font(.caption2)
                .foregroundStyle(ClaudeTheme.statusSuccess)
                .help(device.directRTTMillis.map { "\($0) ms" } ?? "")
        }
    }

    @ViewBuilder
    private func copyTokenButton(for device: PairedDevice) -> some View {
        let token = MobileSyncService.pushToken(for: device)
        let copied = copiedTokenDeviceID == device.id
        Button {
            guard let token, !token.isEmpty else { return }
            copyToClipboard(token, feedback: Binding(
                get: { copiedTokenDeviceID == device.id },
                set: { copiedTokenDeviceID = $0 ? device.id : nil }
            ))
        } label: {
            Label(copied ? "Copied" : "Copy device token", systemImage: copied ? "checkmark" : "doc.on.doc")
                .foregroundStyle(copied ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
        }
        .buttonStyle(.borderless)
        .disabled(token?.isEmpty ?? true)
        .help(copied ? "Copied" : "Copy device token")
    }

    @ViewBuilder
    private func testNotificationButton(for device: PairedDevice) -> some View {
        if testNotificationDeviceID == device.id {
            ProgressView()
                .controlSize(.small)
                .frame(width: 28, height: 28)
        } else {
            Button {
                sendTestNotification(to: device)
            } label: {
                Label("Send test notification", systemImage: "bell.badge")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .disabled(MobileSyncService.pushToken(for: device)?.isEmpty ?? true || sync.connectionState != .connected)
            .help(testNotificationHelp(for: device))
        }
    }

    private func sendTestNotification(to device: PairedDevice) {
        testNotificationDeviceID = device.id
        Task { @MainActor in
            defer { testNotificationDeviceID = nil }
            do {
                try await sync.sendTestNotification(to: device)
                testNotificationAlert = TestNotificationAlert(
                    title: "Test notification sent",
                    message: "Check \(device.displayName) for the Flowcy notification."
                )
            } catch {
                testNotificationAlert = TestNotificationAlert(
                    title: "Test notification failed",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func testNotificationHelp(for device: PairedDevice) -> String {
        if MobileSyncService.pushToken(for: device)?.isEmpty ?? true {
            let app = MobileSyncService.pushProvider(for: device) == "fcm" ? "Flowcy on Android" : "Flowcy"
            return "Open \(app) on this device once so it can register for push notifications."
        }
        if sync.connectionState != .connected {
            return "Connect to the relay before sending a test notification."
        }
        return "Send a push notification to \(device.displayName)."
    }

    private static func deviceIconName(for device: PairedDevice) -> String {
        let platform = device.platform.lowercased()
        if platform.contains("ipad") { return "ipad" }
        if platform.contains("android") { return "candybarphone" }
        return "iphone"
    }
}

private struct TestNotificationAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}
