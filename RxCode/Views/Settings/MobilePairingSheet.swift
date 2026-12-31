import RxCodeCore
import RxCodeSync
import RxMobilePairingUI
import SwiftUI

@Observable
final class MobilePairingSetup {
    enum Step { case server, preferences, scan, done }

    var step: Step
    var selection: RelaySelection
    let guided: Bool

    init(sync: MobileSyncService, presets: [RelayPreset]) {
        let connected = sync.savedRelayServers.first { $0.isEnabled && sync.relayConnectionStates[$0.id] == .connected }
        let preferred = connected ?? sync.savedRelayServers.first(where: \.isEnabled) ?? sync.savedRelayServers.first
        selection = RelaySelection(presets: presets, preferred: preferred)
        guided = sync.pairedDevices.isEmpty || connected == nil
        step = guided ? .server : .scan
    }

    func connect(sync: MobileSyncService, presets: [RelayPreset]) {
        guard var server = selection.server(presets: presets, saved: sync.savedRelayServers) else { return }
        if !sync.savedRelayServers.contains(where: { $0.id == server.id }) {
            sync.addRelayServer(server)
        } else if !server.isEnabled {
            server.isEnabled = true
            sync.updateRelayServer(server)
        }
        selection.source = .saved(server.id)
        if sync.relayConnectionStates[server.id] != .connected {
            Task { await sync.startRelayServer(server) }
        }
        step = guided ? .preferences : .scan
    }
}

struct PairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var sync: MobileSyncService
    let presets: [RelayPreset]
    @State private var setup: MobilePairingSetup
    @State private var code: NSImage?
    @State private var expiresAt: Date?
    @State private var problem: String?
    @State private var accepting = false
    @State private var pairedName = ""

    init(sync: MobileSyncService, catalog: RelayPresetCatalog, setup: MobilePairingSetup? = nil) {
        self.sync = sync
        presets = catalog.presets
        _setup = State(initialValue: setup ?? MobilePairingSetup(sync: sync, presets: catalog.presets))
    }

    private var selectedServer: SavedRelayServer? {
        setup.selection.server(presets: presets, saved: sync.savedRelayServers)
    }

    private var ready: Bool {
        guard let server = selectedServer, server.isEnabled else { return false }
        return sync.relayConnectionStates[server.id] == .connected
    }

    var body: some View {
        VStack(spacing: 18) {
            if setup.guided && setup.step != .done {
                stepIndicator
            }
            VStack(spacing: 18) {
                switch setup.step {
                case .server: serverStep
                case .preferences:
                    heading("How should your Mac connect?", icon: "slider.horizontal.3")
                    MobileAvailabilitySection(sync: sync)
                        .multilineTextAlignment(.leading)
                    Text("You can change these settings later.")
                        .foregroundStyle(.secondary)
                case .scan:
                    if let pending = sync.pendingPairing {
                        heading("Is this your device?", icon: "iphone")
                        Text(pending.displayName)
                            .font(.title2.bold())
                        if !ready {
                            ProgressView("Reconnecting…")
                        } else {
                            Text("Only pair a device you recognize.")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        scanStep
                    }
                case .done:
                    heading("You’re all set", icon: "checkmark.circle.fill")
                    Text("\(pairedName) is paired with this Mac.")
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .padding(24)
        .frame(width: 480, height: 500)
        .disabled(accepting)
        .overlay {
            if accepting {
                ProgressView("Pairing…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .interactiveDismissDisabled(accepting)
        .task(id: setup.step == .scan ? ready : nil) {
            guard setup.step == .scan else { return }
            if ready {
                generateCode()
            } else {
                if sync.pendingPairing == nil { clearCode() }
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, !ready, !accepting else { return }
                clearCode()
                problem = String(localized: "Couldn’t connect. Check your internet or choose another server.")
                setup.step = .server
            }
        }
        .task(id: expiresAt) {
            guard let expiresAt else { return }
            try? await Task.sleep(for: .seconds(max(0, expiresAt.timeIntervalSinceNow)))
            guard !Task.isCancelled, sync.pendingPairing == nil else { return }
            generateCode()
        }
        .onDisappear {
            if !accepting { clearCode() }
        }
    }

    private var stepIndicator: some View {
        let number = setup.step == .server ? 1 : setup.step == .preferences ? 2 : 3
        return HStack(spacing: 12) {
            Text("Step \(number) of 3")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            ProgressView(value: Double(number), total: 3)
                .frame(width: 120)
                .accessibilityHidden(true)
        }
    }

    private func heading(_ title: LocalizedStringKey, icon: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(ClaudeTheme.accent)
            Text(title)
                .font(.title2.bold())
        }
    }

    private var serverStep: some View {
        VStack(spacing: 18) {
            heading("Connect your devices", icon: "laptopcomputer.and.iphone")
            Text("A relay server passes messages between your Mac and phone. Only your devices can read them.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: 345)
            RelayServerFields(selection: $setup.selection, presets: presets, saved: sync.savedRelayServers)
                .multilineTextAlignment(.leading)
                .padding(18)
                .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 14))
                .onChange(of: setup.selection.source) { problem = nil }
            if let problem {
                Text(problem).foregroundStyle(ClaudeTheme.statusError)
            }
        }
    }

    @ViewBuilder
    private var scanStep: some View {
        if let code, let expiresAt, ready {
            Text("Scan this code")
                .font(.title2.bold())
            VStack(spacing: 4) {
                Text("Scan with Camera on your iPhone or iPad.")
                Text("Or open Agents → \(Image(systemName: "desktopcomputer")) → Pair Runtime in Flowcy.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Image(nsImage: code)
                .interpolation(.none)
                .resizable()
                .frame(width: 224, height: 224)
                .padding(14)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("Pairing QR code")
            HStack {
                Text("New code in \(expiresAt, style: .timer)")
                    .monospacedDigit()
                    .fixedSize()
                Button("Refresh code", systemImage: "arrow.clockwise") { generateCode() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .foregroundStyle(.secondary)
        } else if let problem {
            Text(problem).foregroundStyle(ClaudeTheme.statusError)
            Button("Try again") { generateCode() }
        } else {
            ProgressView("Connecting…")
        }
    }

    private var footer: some View {
        HStack {
            if setup.step == .done {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            } else if setup.step == .scan, let request = sync.pendingPairing {
                Button("Don’t pair", role: .cancel) { dismiss() }
                Spacer()
                Button("Pair device") {
                    accepting = true
                    Task {
                        do {
                            try await sync.acceptPendingPairing()
                            pairedName = request.displayName
                            setup.step = .done
                        } catch {
                            clearCode()
                            problem = String(localized: "Couldn’t reach your device. Reconnect and scan again.")
                            setup.step = .server
                        }
                        accepting = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!ready)
            } else {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                switch setup.step {
                case .server:
                    Button(connectTitle) {
                        problem = nil
                        setup.connect(sync: sync, presets: presets)
                    }
                    .disabled(selectedServer == nil)
                    .keyboardShortcut(.defaultAction)
                case .preferences:
                    Button("Back") { setup.step = .server }
                    Button("Show QR code") { setup.step = .scan }
                        .keyboardShortcut(.defaultAction)
                case .scan:
                    Button(setup.guided ? "Back" : "Change server") {
                        clearCode()
                        setup.step = setup.guided ? .preferences : .server
                    }
                case .done: EmptyView()
                }
            }
        }
        .controlSize(.large)
    }

    private var connectTitle: LocalizedStringKey {
        if ready { return "Continue" }
        if selectedServer?.isEnabled == false { return "Turn on and connect" }
        if let server = selectedServer, sync.savedRelayServers.contains(where: { $0.id == server.id }) {
            return "Connect"
        }
        return "Add and connect"
    }

    private func generateCode() {
        guard setup.step == .scan, ready, let server = selectedServer, sync.pendingPairing == nil else { return }
        guard let token = sync.beginPairing(viaServer: server) else { return }
        expiresAt = token.expiresAt
        guard let string = try? token.qrString(),
              let image = BridgeQRCode.generateNSImage(from: string) else {
            clearCode()
            problem = String(localized: "Couldn’t create a code. Try again or choose another server.")
            return
        }
        problem = nil
        code = image
    }

    private func clearCode() {
        if sync.isPairing && sync.pairingToken?.expiresAt == expiresAt { sync.cancelPairing() }
        code = nil
        expiresAt = nil
    }
}
