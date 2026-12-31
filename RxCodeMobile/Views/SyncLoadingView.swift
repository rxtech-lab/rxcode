import SwiftUI
import RxCodeCore

/// Shared by the desktop mirror and directly paired runtimes.
struct SyncLoadingView: View {
    static let minimumDuration: Duration = .seconds(2)

    enum Host {
        case mac(desktops: [PairedDesktop], activeID: String?, timedOut: Bool, select: (PairedDesktop) -> Void)
        case runtime(name: String, error: String?, settings: () -> Void)

        var name: String {
            switch self {
            case let .mac(desktops, activeID, _, _):
                guard let desktop = desktops.first(where: { $0.id == activeID }) else {
                    return String(localized: "your Mac")
                }
                return desktop.displayName.isEmpty ? String(localized: "Unknown Mac") : desktop.displayName
            case .runtime(let name, _, _):
                return name.isEmpty ? String(localized: "Runtime") : name
            }
        }

        var title: Text {
            switch self {
            case .mac: Text("Syncing with Mac")
            case .runtime: Text("Syncing with Runtime")
            }
        }

        var symbol: String {
            switch self {
            case .mac: "laptopcomputer"
            case .runtime: "server.rack"
            }
        }

        var failure: (title: LocalizedStringKey, detail: Text)? {
            switch self {
            case .mac(_, _, true, _):
                ("Connection Timed Out", Text("Unable to connect to your Mac. Make sure Flowcy is running on your desktop and both devices have an internet connection."))
            case .runtime(_, let error?, _):
                ("Runtime Unavailable", Text(error))
            default: nil
            }
        }
    }

    let host: Host
    let onRetry: () -> Void
    @Environment(\.closeRemoteWorkspace) private var closeRemoteWorkspace

    @State private var pulseScale: CGFloat = 1.0
    @State private var orbRotation: Double = 0
    @State private var shimmerOffset: CGFloat = -200
    @State private var appeared = false
    @State private var animationStartTask: Task<Void, Never>?
    @State private var shimmerTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let failure = host.failure {
                failureView(title: failure.title, detail: failure.detail)
            } else {
                loadingView
            }
        }
        .overlay(alignment: .topTrailing) { connectionScreenCloseButton }
    }

    @ViewBuilder
    private var connectionScreenCloseButton: some View {
        if let closeRemoteWorkspace {
            Button {
                MobileHaptics.buttonTap()
                closeRemoteWorkspace()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel("Close")
            .accessibilityIdentifier("close-connection-screen")
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .buttonBorderShape(.circle)
            .frame(minWidth: 44, minHeight: 44)
            .padding()
        }
    }

    private var loadingView: some View {
        ZStack {
            // Background gradient
            backgroundGradient
                .ignoresSafeArea()

            // Floating background orbs
            floatingOrbs
                .ignoresSafeArea()

            // Main content
            VStack(spacing: 32) {
                Spacer()

                // Animated orb container
                animatedOrbView
                    .scaleEffect(appeared ? 1 : 0.8)
                    .opacity(appeared ? 1 : 0)

                // Text content
                VStack(spacing: 16) {
                    host.title
                        .font(.title.weight(.semibold))
                        .foregroundStyle(.primary)

                    HStack(spacing: 6) {
                        Text("Connecting to \(host.name)")
                            .font(.body)
                            .foregroundStyle(.secondary)

                        AnimatedDotsView()
                    }
                }
                .multilineTextAlignment(.center)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 20)

                // Shimmer bar
                shimmerBar
                    .padding(.top, 8)
                    .opacity(appeared ? 1 : 0)

                Spacer()
                Spacer()
            }
            .padding(.horizontal, 40)
        }
        .onAppear {
            resetAnimations()
            startAnimations()
            withAnimation(.easeOut(duration: 0.6)) {
                appeared = true
            }
        }
        .onDisappear {
            stopAnimations()
        }
    }

    // MARK: - Connection failure

    private func failureView(title: LocalizedStringKey, detail: Text) -> some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 32) {
                    Spacer()
                    failureIconView

                    VStack(spacing: 16) {
                        Text(title)
                            .font(.title.weight(.semibold))
                        detail
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)

                    if case let .mac(desktops, activeID, _, select) = host, desktops.count > 1 {
                        desktopPicker(desktops, activeID: activeID, select: select)
                    }
                    failureActions

                    Spacer()
                    Spacer()
                }
                .padding(.horizontal, 40)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background { backgroundGradient.ignoresSafeArea() }
    }

    private var failureActions: some View {
        VStack(spacing: 12) {
            Button {
                MobileHaptics.buttonTap()
                onRetry()
            } label: {
                Label("Try Again", systemImage: "arrow.clockwise")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(ClaudeTheme.accent)
            .controlSize(.large)
            .accessibilityIdentifier("sync-retry")

            if case .runtime(_, _, let settings) = host {
                Button("Settings") {
                    MobileHaptics.buttonTap()
                    settings()
                }
            }
        }
        .frame(maxWidth: 360)
        .padding(.top, 8)
    }

    private func desktopPicker(_ pairedDesktops: [PairedDesktop], activeID: String?,
                               select: @escaping (PairedDesktop) -> Void) -> some View {
        let desktopSelection = Binding(
            get: { activeID ?? pairedDesktops.first?.id ?? "" },
            set: { selectedID in
                guard let desktop = pairedDesktops.first(where: { $0.id == selectedID }) else { return }
                select(desktop)
            }
        )
        return VStack(alignment: .leading, spacing: 8) {
            Label("Connect to", systemImage: "desktopcomputer")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            Picker("Mac", selection: desktopSelection) {
                ForEach(pairedDesktops) { desktop in
                    Text(desktopPickerTitle(desktop))
                        .tag(desktop.id)
                }
            }
            .pickerStyle(.menu)
            .stableMenu(for: activeID, pairedDesktops.map(\.id), pairedDesktops.map(desktopPickerTitle))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .mobileCardSurface()
        }
        .frame(maxWidth: 360)
        .padding(.top, 4)
    }

    private func desktopPickerTitle(_ desktop: PairedDesktop) -> String {
        let name = desktop.displayName.isEmpty ? "Unknown Mac" : desktop.displayName
        guard let relay = desktop.relayDisplayName else { return name }
        return "\(name) (\(relay))"
    }

    private var failureIconView: some View {
        ZStack {
            // Outer glow (dimmer than loading state)
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color.orange.opacity(0.15),
                            Color.orange.opacity(0.05),
                            .clear
                        ],
                        center: .center,
                        startRadius: 40,
                        endRadius: 100
                    )
                )
                .frame(width: 200, height: 200)

            // Central glass circle
            ZStack {
                // Glass background with blur
                Circle()
                    .fill(MobileCard.surface)
                    .frame(width: 110, height: 110)

                // Warning ring
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.orange.opacity(0.8),
                                Color.orange.opacity(0.5)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 3
                    )
                    .frame(width: 95, height: 95)

                // Warning icon
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [
                                Color.orange,
                                Color.orange.opacity(0.75)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
            .shadow(color: Color.orange.opacity(0.15), radius: 20, x: 0, y: 8)
        }
        .frame(width: 200, height: 200)
    }

    // MARK: - Background

    private var backgroundGradient: some View {
        ZStack {
            // Base gradient
            LinearGradient(
                colors: [
                    Color(UIColor.systemBackground),
                    Color(UIColor.systemBackground).opacity(0.95)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            // Accent color wash
            RadialGradient(
                colors: [
                    ClaudeTheme.accent.opacity(0.08),
                    ClaudeTheme.accent.opacity(0.03),
                    .clear
                ],
                center: .center,
                startRadius: 100,
                endRadius: 400
            )
        }
    }

    private var floatingOrbs: some View {
        GeometryReader { geo in
            ZStack {
                // Top-right orb
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                ClaudeTheme.accent.opacity(0.15),
                                ClaudeTheme.accent.opacity(0.05),
                                .clear
                            ],
                            center: .center,
                            startRadius: 20,
                            endRadius: 120
                        )
                    )
                    .frame(width: 240, height: 240)
                    .offset(x: geo.size.width * 0.3, y: -geo.size.height * 0.15)
                    .scaleEffect(pulseScale * 0.9 + 0.1)

                // Bottom-left orb
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 0.4, green: 0.6, blue: 0.9).opacity(0.12),
                                Color(red: 0.5, green: 0.4, blue: 0.85).opacity(0.04),
                                .clear
                            ],
                            center: .center,
                            startRadius: 30,
                            endRadius: 150
                        )
                    )
                    .frame(width: 300, height: 300)
                    .offset(x: -geo.size.width * 0.35, y: geo.size.height * 0.25)
                    .scaleEffect(1.1 - (pulseScale - 1) * 0.5)
            }
        }
    }

    // MARK: - Animated Orb

    private var animatedOrbView: some View {
        ZStack {
            // Outer glow
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            ClaudeTheme.accent.opacity(0.25),
                            ClaudeTheme.accent.opacity(0.08),
                            .clear
                        ],
                        center: .center,
                        startRadius: 40,
                        endRadius: 120
                    )
                )
                .frame(width: 240, height: 240)
                .scaleEffect(pulseScale)

            // Orbiting dots
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(orbGradient(for: index))
                    .frame(width: 14, height: 14)
                    .shadow(color: orbShadowColor(for: index), radius: 8, x: 0, y: 2)
                    .offset(x: 55)
                    .rotationEffect(.degrees(orbRotation + Double(index) * 120))
            }

            // Central glass circle
            ZStack {
                // Glass background with blur
                Circle()
                    .fill(MobileCard.surface)
                    .frame(width: 110, height: 110)

                // Inner gradient ring
                Circle()
                    .strokeBorder(
                        AngularGradient(
                            colors: [
                                ClaudeTheme.accent.opacity(0.9),
                                ClaudeTheme.accent.opacity(0.3),
                                Color.white.opacity(0.4),
                                ClaudeTheme.accent.opacity(0.7),
                                ClaudeTheme.accent.opacity(0.9)
                            ],
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(360)
                        ),
                        lineWidth: 3.5
                    )
                    .frame(width: 95, height: 95)
                    .rotationEffect(.degrees(-orbRotation * 0.5))

                Image(systemName: host.symbol)
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [
                                ClaudeTheme.accent,
                                ClaudeTheme.accent.opacity(0.75)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .scaleEffect(0.95 + (pulseScale - 1) * 0.3)
            }
            .shadow(color: ClaudeTheme.accent.opacity(0.2), radius: 20, x: 0, y: 8)
        }
        .frame(width: 240, height: 240)
    }

    // MARK: - Shimmer Bar

    private var shimmerBar: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color.secondary.opacity(0.15))
            .frame(width: 160, height: 6)
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .fill(
                        LinearGradient(
                            colors: [
                                .clear,
                                ClaudeTheme.accent.opacity(0.5),
                                .clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: 80)
                    .offset(x: shimmerOffset)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - Helpers

    private func orbGradient(for index: Int) -> LinearGradient {
        let colors: [[Color]] = [
            [ClaudeTheme.accent, ClaudeTheme.accent.opacity(0.7)],
            [Color(red: 0.4, green: 0.6, blue: 0.9), Color(red: 0.5, green: 0.4, blue: 0.85)],
            [Color(red: 0.9, green: 0.5, blue: 0.6), Color(red: 0.95, green: 0.6, blue: 0.4)]
        ]
        return LinearGradient(
            colors: colors[index % colors.count],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func orbShadowColor(for index: Int) -> Color {
        let colors: [Color] = [
            ClaudeTheme.accent.opacity(0.4),
            Color(red: 0.4, green: 0.6, blue: 0.9).opacity(0.4),
            Color(red: 0.9, green: 0.5, blue: 0.6).opacity(0.4)
        ]
        return colors[index % colors.count]
    }

    private func startAnimations() {
        animationStartTask?.cancel()
        animationStartTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, host.failure == nil else { return }

            withAnimation(
                .easeInOut(duration: 2.0)
                .repeatForever(autoreverses: true)
            ) {
                pulseScale = 1.12
            }

            withAnimation(
                .linear(duration: 5.0)
                .repeatForever(autoreverses: false)
            ) {
                orbRotation = 360
            }

            startShimmerLoop()
        }
    }

    private func resetAnimations() {
        stopAnimations()
        pulseScale = 1.0
        orbRotation = 0
        shimmerOffset = -200
        appeared = false
    }

    private func stopAnimations() {
        animationStartTask?.cancel()
        animationStartTask = nil
        shimmerTask?.cancel()
        shimmerTask = nil
    }

    private func startShimmerLoop() {
        shimmerTask?.cancel()
        shimmerTask = Task { @MainActor in
            while !Task.isCancelled {
                shimmerOffset = -200
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 1.8)) {
                    shimmerOffset = 200
                }
                try? await Task.sleep(for: .milliseconds(1800))
            }
        }
    }
}

/// Animated ellipsis dots for loading text
private struct AnimatedDotsView: View {
    @State private var dotCount = 0

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 5, height: 5)
                    .opacity(index < dotCount ? 1 : 0.3)
            }
        }
        .task {
            // Each reconnect gets a new splash. Stop ticking as soon as it leaves.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(400)) }
                catch { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    dotCount = (dotCount + 1) % 4
                }
            }
        }
    }
}

// MARK: - Transition Modifier

extension AnyTransition {
    /// A smooth transition for the loading splash screen
    static var splashTransition: AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: 0.3)),
            removal: .opacity.combined(with: .scale(scale: 1.05)).animation(.easeIn(duration: 0.4))
        )
    }

    /// A smooth transition for the main content appearing after loading
    static var contentTransition: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.98)).animation(.spring(duration: 0.5, bounce: 0.1)),
            removal: .opacity.animation(.easeOut(duration: 0.2))
        )
    }
}

// MARK: - Preview

#Preview {
    SyncLoadingView(host: .mac(desktops: [], activeID: nil, timedOut: false, select: { _ in })) {}
}
