import RxCodeChatKit
import RxCodeCore
import SwiftUI

extension View {
    func browserLinkSheet(_ request: Binding<FlowcySetupLink?>, appState: AppState) -> some View {
        sheet(item: request) { link in
            FlowcySetupSheet(link: link)
                .environment(appState)
        }
    }
}

private struct FlowcySetupSheet: View {
    @Environment(AppState.self) private var appState
    let link: FlowcySetupLink

    var body: some View {
        switch (link.destination, link.machine) {
        case (.runtime(let request, let client, let server), _):
            BrowserLinkSheet(linker: .init(request: request, client: client, autopilot: appState.autopilot, sync: .shared), server: server)
        case (.pairedLinux(let request, let client), _):
            BrowserLinkSheet(linker: .init(request: request, client: client, autopilot: appState.autopilot, sync: .shared, manageAgents: true),
                             server: nil, chooseLinux: true)
        case (.agents, nil):
            AgentClientCatalogSheet(search: link.query ?? "").frame(width: 640, height: 600)
        case (.mcp, nil): MCPMarketplaceSheet(search: link.query ?? "")
        case (.skills, nil): SkillMarketView(search: link.query)
        case (.agents, let machine?): RuntimeSetupSheet(.agents, machine: machine, search: link.query)
        case (.mcp, let machine?): RuntimeSetupSheet(.mcp, machine: machine, search: link.query)
        case (.skills, let machine?): RuntimeSetupSheet(.skills, machine: machine, search: link.query)
        }
    }
}

private struct BrowserLinkSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State var linker: BrowserLinker
    let server: FlowcySetupLink.Server?
    var chooseLinux = false
    @State private var paired: RemoteAgents.Machine?
    @State private var signingIn = false
    @State private var attempt = 0
    @State private var connecting = false

    private var signedIn: Bool { appState.rxAuth.isAuthenticated }

    var body: some View {
        Group {
            if signedIn, case .choosing(let browser) = linker.phase, chooseLinux {
                PairedLinuxPicker(browser: browser, machines: RemoteAgents.machines, close: { dismiss() }) { machine in
                    paired = machine
                    connecting = true
                }
                .disabled(connecting)
            } else if signedIn, case .choosing = linker.phase, let server, paired == nil {
                NavigationStack {
                    RuntimeSSHSetup(host: server.host, user: server.user, port: server.port, useKey: server.useKey,
                                    onPaired: { paired = $0 }) { arguments, onExit in
                        AnyView(EmbeddedTerminalView(executable: "/usr/bin/ssh", arguments: arguments, onProcessTerminated: onExit)
                            .frame(minWidth: 700, minHeight: 500, maxHeight: .infinity))
                    }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
                }
                .frame(width: 760, height: 600)
            } else {
                BrowserLinkContent(
                    phase: linker.phase, signedIn: signedIn, computer: paired?.name ?? MobileSyncService.shared.localDeviceName,
                    signIn: { signingIn = true }, connect: { connecting = true },
                    retry: { attempt += 1 }, close: { dismiss() }
                )
            }
        }
        .interactiveDismissDisabled(connecting)
        .task(id: "\(attempt)-\(signedIn)") {
            await appState.initialize()
            if signedIn && !Task.isCancelled { await linker.check() }
        }
        .task(id: connecting) {
            guard connecting else { return }
            if let paired {
                await linker.connect(to: paired)
            } else if !chooseLinux && server == nil {
                await linker.connect()
            }
            connecting = false
        }
        .sheet(isPresented: $signingIn) {
            RxAuthSignInView(subtitle: "Use the same account as in your browser.")
        }
    }
}

struct PairedLinuxPicker: View {
    let browser: String
    let machines: [RemoteAgents.Machine]
    var refresh: () async -> Void = { await RemoteAgents.refresh() }
    let close: () -> Void
    let connect: (RemoteAgents.Machine) -> Void
    @State var selection: String?
    @State private var refreshID = 0
    @State private var refreshing = false

    private var selected: RemoteAgents.Machine? {
        machines.first { $0.id == selection && $0.isConnected }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            if machines.isEmpty {
                ContentUnavailableView("No Paired Runtimes", systemImage: "server.rack",
                    description: Text("Pair a Linux runtime in Settings → Devices & Runtime, then refresh."))
                    .frame(height: 158)
            } else {
                runtimeList
                access
            }
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Allow and Connect") {
                    if let selected { connect(selected) }
                }
                .buttonStyle(.borderedProminent)
                .tint(ClaudeTheme.accent)
                .disabled(selected == nil)
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: refreshID) {
            refreshing = true
            await refresh()
            refreshing = false
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "server.rack")
                .font(.system(size: 23, weight: .medium))
                .foregroundStyle(ClaudeTheme.accent)
                .frame(width: 46, height: 46)
                .background(ClaudeTheme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Choose a Linux Runtime").font(.title2.bold())
                Text(verbatim: browser).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button {
                refreshID += 1
            } label: {
                Label("Refresh runtimes", systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
                    .opacity(refreshing ? 0 : 1)
                    .overlay { if refreshing { ProgressView().controlSize(.small) } }
            }
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .disabled(refreshing)
            .help("Refresh runtimes")
        }
    }

    private var runtimeList: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return ScrollView {
            VStack(spacing: 0) {
                ForEach(machines) { machine in
                    row(machine)
                        .overlay(alignment: .bottom) {
                            if machine.id != machines.last?.id { Divider().padding(.leading, 48) }
                        }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(CGFloat(machines.count), 4.5) * 50)
        .background(.quaternary.opacity(0.55), in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.primary.opacity(0.09)))
    }

    private func row(_ machine: RemoteAgents.Machine) -> some View {
        let chosen = selected?.id == machine.id
        return Button {
            selection = machine.id
        } label: {
            HStack(spacing: 12) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(chosen ? ClaudeTheme.accent : Color.secondary.opacity(0.55))
                    .frame(width: 20)
                    .accessibilityHidden(true)
                Text(verbatim: machine.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    Circle().fill(machine.isConnected ? Color.green : Color.secondary).frame(width: 7, height: 7)
                    Text(machine.isConnected ? "Connected" : "Offline")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .frame(height: 50)
            .background(chosen ? ClaudeTheme.accent.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!machine.isConnected)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(machine.name)
    }

    private var access: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Direct browser access").font(.headline)
                Text("This browser can read chats, edit files, run tasks, approve actions and manage agents, skills and MCP servers, even when this Mac is off.")
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Renders one step from plain values, so it works without an account or a connection.
struct BrowserLinkContent: View {
    let phase: BrowserLinker.Phase
    let signedIn: Bool
    let computer: String
    var signIn: () -> Void = {}
    var connect: () -> Void = {}
    var retry: () -> Void = {}
    var close: () -> Void = {}

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 18) {
                if signedIn { step } else { signInStep }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer.controlSize(.large)
        }
        .padding(24)
        .frame(width: 480, height: 360)
        .disabled(phase == .linking)
        .overlay {
            if phase == .linking {
                ProgressView("Connecting…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .sensoryFeedback(trigger: phase) { _, phase in
            switch phase {
            case .done: .success
            case .failed: .error
            default: nil
            }
        }
    }

    private var signInStep: some View {
        Group {
            heading("Sign in to Flowcy", icon: "person.crop.circle")
            Text("Use the same account as in your browser. That’s how your Mac knows it’s really you.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var step: some View {
        switch phase {
        case .checking:
            ProgressView("Checking your link…")
        case .choosing(let browser): choice(browser)
        case .linking: choice("")
        case .done(let computer):
            heading("You’re connected", icon: "checkmark.circle.fill")
            Text("You can now chat with the agents on \(computer) from your browser. Keep it turned on and online.")
                .foregroundStyle(.secondary)
        case .failed(let message):
            heading("That didn’t work", icon: "exclamationmark.triangle")
            Text(verbatim: message).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    @ViewBuilder private func choice(_ browser: String) -> some View {
        heading("Chat from your browser?", icon: "laptopcomputer.and.arrow.down")
        if !browser.isEmpty { Text(verbatim: browser).font(.headline) }
        Text("Connect this browser to \(computer)?")
            .foregroundStyle(.secondary)
        Text("It can read your chats, send messages to your agents and approve what they do.")
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    private func heading(_ title: LocalizedStringKey, icon: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(ClaudeTheme.accent)
                .accessibilityHidden(true)
            Text(title).font(.title2.bold())
        }
    }

    private var footer: some View {
        HStack {
            if case .done = phase {
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Spacer()
                if !signedIn {
                    Button("Sign In…", action: signIn).keyboardShortcut(.defaultAction)
                } else if case .failed = phase {
                    Button("Try Again", action: retry).keyboardShortcut(.defaultAction)
                } else {
                    Button("Connect", action: connect)
                        .disabled(phase == .checking)
                }
            }
        }
    }
}
