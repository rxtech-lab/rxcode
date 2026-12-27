import RxCodeChatKit
import SwiftUI
import PhotosUI
import RxCodeSync
import RxMobilePairingUI
import os

private let onboardingLogger = Logger(subsystem: "com.claudework", category: "Onboarding")

struct OnboardingView: View {
    enum PairedRuntime {
        case mac
        case remote(RemoteAgents.Machine)
    }

    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let onViewTasks: (() -> Void)?
    let showsCancelButton: Bool
    @Binding var pairingURL: URL?
    let onPairingCompleted: ((PairedRuntime) -> Void)?
    @State private var invitation: RuntimePairingLink?
    @State private var selectedRuntime: RemoteAgents.Machine?
    @State private var enteringLink = false
    @State private var pairingLink = ""
    @State private var showScanner = false
    @State private var showScanOptions = false
    @State private var photoPickerShown = false
    @State private var photoItem: PhotosPickerItem?
    @State private var pairingError: String?
    @State private var displayName: String = UIDevice.current.name
    @FocusState private var nameFocused: Bool

    init(
        showsCancelButton: Bool = false,
        onViewTasks: (() -> Void)? = nil,
        pairingURL: Binding<URL?> = .constant(nil),
        onPairingCompleted: ((PairedRuntime) -> Void)? = nil
    ) {
        self.onViewTasks = onViewTasks
        self.showsCancelButton = showsCancelButton
        _pairingURL = pairingURL
        self.onPairingCompleted = onPairingCompleted
    }

    var body: some View {
        ZStack {
            BackdropOrbs()

            ScrollView {
                VStack(spacing: 28) {
                    if let onViewTasks {
                        Button("View Tasks", systemImage: "checklist", action: onViewTasks)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("view-tasks-offline")
                        Text("Manage your cloud projects without connecting to a runtime.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    hero
                    instructions
                    deviceNameField
                    scanButton
                    if let err = combinedError {
                        errorBanner(err)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 40)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .disabled(state.pairingStatus == .inProgress)
            .blur(radius: state.pairingStatus == .inProgress ? 6 : 0)

            if state.pairingStatus == .inProgress {
                pairingOverlay
                    .transition(.opacity)
            }
        }
        .interactiveDismissDisabled(state.pairingStatus == .inProgress)
        .animation(.smooth(duration: 0.25), value: pairingError)
        .animation(.smooth(duration: 0.25), value: state.pairingStatus)
        .onChange(of: pairingURL, initial: true) { _, url in
            guard let url else { return }
            pairingURL = nil
            handleScan(url.absoluteString)
        }
        .navigationDestination(item: $invitation) { link in
            RuntimePairing(link) { machine in
                MobileHaptics.connected()
                if let onPairingCompleted {
                    onPairingCompleted(.remote(machine))
                } else {
                    invitation = nil
                    selectedRuntime = machine
                }
            }
            .id(link.id)
            .navigationBarTitleDisplayMode(.inline)
        }
        .fullScreenCover(item: $selectedRuntime) { RemoteRuntimeWorkspace($0) }
        .confirmationDialog(
            "Pair Runtime",
            isPresented: $showScanOptions,
            titleVisibility: .visible
        ) {
            Button {
                MobileHaptics.buttonTap()
                showScanner = true
            } label: {
                Label("Scan with Camera", systemImage: "camera.viewfinder")
            }

            Button {
                MobileHaptics.buttonTap()
                // Trigger photo picker by toggling state in next runloop tick
                // so the dialog can dismiss first.
                DispatchQueue.main.async { presentPhotoPicker() }
            } label: {
                Label("Choose from Photos", systemImage: "photo.on.rectangle")
            }

            Button("Enter Pairing Link", systemImage: "link") {
                MobileHaptics.buttonTap()
                enteringLink = true
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Enter Pairing Link", isPresented: $enteringLink) {
            SecureField("Pairing link", text: $pairingLink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Continue") {
                handleScan(pairingLink.trimmingCharacters(in: .whitespacesAndNewlines))
                pairingLink = ""
            }.disabled(pairingLink.isEmpty)
            Button("Cancel", role: .cancel) { pairingLink = "" }
        }
        .sheet(isPresented: $showScanner) {
            NavigationStack {
                QRScannerView { result in
                    showScanner = false
                    handleScan(result)
                }
                .ignoresSafeArea()
                .navigationTitle("Scan QR")
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            MobileHaptics.buttonTap()
                            showScanner = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(.body.weight(.semibold))
                        }
                    }
                }
            }
            .mobileSheetPresentation()
        }
        .photosPicker(
            isPresented: $photoPickerShown,
            selection: $photoItem,
            matching: .images,
            photoLibrary: .shared()
        )
        .onChange(of: photoItem) { _, newItem in
            guard let newItem else { return }
            Task { await loadAndDecode(item: newItem) }
        }
        .toolbar {
            if showsCancelButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        MobileHaptics.buttonTap()
                        state.cancelPairing()
                        dismiss()
                    }
                }
            }
        }
    }

    private func presentPhotoPicker() { photoPickerShown = true }

    // MARK: - Sections

    private var hero: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(LinearGradient(
                        colors: [
                            Color.accentColor.opacity(0.22),
                            Color.accentColor.opacity(0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .frame(width: 112, height: 112)

                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 46, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            .shadow(color: Color.accentColor.opacity(0.25), radius: 18, y: 10)

            Text("Pair Runtime")
                .font(.title.weight(.semibold))
        }
        .padding(.top, 12)
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepRow(number: 1, text: "In Mac settings, choose Pair New Device or Show QR Code for a runtime. On Linux, run rxcode pair.")
            stepRow(number: 2, text: "Scan the QR code with Camera or use the button below.")
            stepRow(number: 3, text: "Approve on your Mac or in the terminal. If a code appears, check that both codes match.")
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mobileCardSurface()
    }

    private func stepRow(number: Int, text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(number)")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 26, height: 26)
                .background(Color.accentColor.opacity(0.14), in: Circle())
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var deviceNameField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Device name", systemImage: "tag")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Image(systemName: "iphone")
                    .foregroundStyle(.secondary)
                TextField("Device name", text: $displayName)
                    .textFieldStyle(.plain)
                    .submitLabel(.done)
                    .focused($nameFocused)
                if !displayName.isEmpty {
                    Button {
                        displayName = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .mobileCardSurface()
        }
    }

    private var scanButton: some View {
        Button {
            MobileHaptics.buttonTap()
            showScanOptions = true
        } label: {
            Label("Scan QR Code", systemImage: "qrcode.viewfinder")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(.accentColor)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                MobileHaptics.buttonTap()
                pairingError = nil
                state.dismissPairingError()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .mobileCardSurface(rail: .red)
    }

    private var combinedError: String? {
        if case .failed(let message) = state.pairingStatus { return message }
        return pairingError
    }

    private var pairingOverlay: some View {
        ZStack {
            Rectangle()
                .fill(Color.black.opacity(0.25))
                .ignoresSafeArea()

            VStack(spacing: 18) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.accentColor)
                VStack(spacing: 4) {
                    Text("Pairing with your Mac…")
                        .font(.headline)
                    Text("Click Pair device on your Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Button {
                    MobileHaptics.buttonTap()
                    onboardingLogger.info("user cancelled pairing")
                    state.cancelPairing()
                } label: {
                    Text("Cancel")
                        .frame(maxWidth: 180)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .padding(.top, 4)
            }
            .padding(28)
            .frame(maxWidth: 320)
            .mobileCardSurface()
            .shadow(color: .black.opacity(0.2), radius: 24, y: 12)
        }
    }

    // MARK: - Scan handling

    private func handleScan(_ value: String) {
        MobileHaptics.qrScanned()
        onboardingLogger.info("handleScan received payload length=\(value.count, privacy: .public)")
        if let url = URL(string: value), let link = RuntimePairingLink(url) {
            pairingError = nil
            state.dismissPairingError()
            invitation = link
            return
        }
        invitation = nil
        do {
            let token = try PairingToken.parse(value)
            onboardingLogger.info("parsed token expired=\(token.isExpired, privacy: .public)")
            onboardingLogger.info("parsed token relayURL=\(token.relayURL, privacy: .public)")
            guard !token.isExpired else {
                pairingError = String(localized: "That code expired. Scan the new one on your Mac.")
                return
            }
            pairingError = nil
            Task {
                onboardingLogger.info("starting pair task displayName=\(displayName, privacy: .public)")
                await state.pair(with: token, displayName: displayName)
                // pair() only sends the request; wait for the desktop to accept.
                // The pairingStatus changes to .idle on success or .failed on error.
                onboardingLogger.info("pair request sent, waiting for ack...")
                await waitForPairingResult(expectedPubkey: token.desktopPubkeyHex)
            }
        } catch {
            onboardingLogger.error("token parse failed: \(error.localizedDescription, privacy: .public)")
            pairingError = String(localized: "Scan the pairing code shown in RxCode or by rxcode pair.")
        }
    }

    /// Waits for the pairing handshake to complete (success or failure).
    private func waitForPairingResult(expectedPubkey: String) async {
        // Wait until pairingStatus is no longer .inProgress
        while state.pairingStatus == .inProgress {
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
        }
        onboardingLogger.info("pair task finished isPaired=\(state.isPaired, privacy: .public) status=\(String(describing: state.pairingStatus), privacy: .public)")
        if state.isPaired, state.pairedDesktopPubkey == expectedPubkey {
            onPairingCompleted?(.mac)
        }
    }

    private func loadAndDecode(item: PhotosPickerItem) async {
        onboardingLogger.info("loadAndDecode start")
        defer { photoItem = nil }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                onboardingLogger.error("photo picker returned nil data")
                pairingError = String(localized: "Couldn't read the selected image.")
                return
            }
            guard let image = UIImage(data: data) else {
                onboardingLogger.error("UIImage init failed bytes=\(data.count, privacy: .public)")
                pairingError = String(localized: "Couldn't read the selected image.")
                return
            }
            onboardingLogger.info("decoded image size=\(image.size.debugDescription, privacy: .public)")
            if let payload = BridgeQRCode.decode(image: image) {
                onboardingLogger.info("QR decoded from photo length=\(payload.count, privacy: .public)")
                handleScan(payload)
            } else {
                onboardingLogger.error("no QR found in photo")
                pairingError = String(localized: "No QR code found in that image.")
            }
        } catch {
            onboardingLogger.error("loadTransferable error: \(error.localizedDescription, privacy: .public)")
            pairingError = String(localized: "Couldn't load the selected image.")
        }
    }
}

// MARK: - Background

private struct BackdropOrbs: View {
    @State private var animate = false

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(.systemBackground),
                    Color.accentColor.opacity(0.06)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            Circle()
                .fill(Color.accentColor.opacity(0.35))
                .frame(width: 320, height: 320)
                .blur(radius: 80)
                .offset(x: animate ? -120 : -160, y: animate ? -220 : -260)

            Circle()
                .fill(Color.blue.opacity(0.25))
                .frame(width: 280, height: 280)
                .blur(radius: 90)
                .offset(x: animate ? 140 : 180, y: animate ? 260 : 220)

            Circle()
                .fill(Color.purple.opacity(0.18))
                .frame(width: 220, height: 220)
                .blur(radius: 90)
                .offset(x: animate ? -100 : -60, y: animate ? 180 : 220)
        }
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.easeInOut(duration: 8).repeatForever(autoreverses: true)) {
                animate = true
            }
        }
    }
}
