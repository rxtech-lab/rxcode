#if os(macOS)
import RxCodeCore
import RxMobilePairingUI
import SwiftUI

/// Shows a QR code that pairs a phone or tablet directly with a runtime.
struct RuntimeInviteSheet: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    @State private var inviter: RuntimeInviter
    @State private var attempt = 0

    init(machine: ExecutionMachine) {
        self.machine = machine
        _inviter = State(
            initialValue: RuntimeInviter(machine: machine) {
                try await RuntimeDirectory.shared.request($0, on: machine)
            })
    }

    var body: some View {
        RuntimeInviteContent(
            machine: machine.name, phase: inviter.phase, approving: inviter.approving,
            supportsAgentAccess: RuntimeDirectory.shared.statuses[machine.id]?.allows(.agentInvites) == true,
            refresh: { attempt += 1 },
            approve: { access in Task { await inviter.approve(manageAgents: access) } }, close: { dismiss() }
        )
        .interactiveDismissDisabled(inviter.approving)
        .task(id: attempt) { await inviter.run() }
        .onDisappear { Task { await inviter.cancel() } }
    }
}

/// Renders one step from plain values, so it works without a connection.
struct RuntimeInviteContent: View {
    let machine: String
    let phase: RuntimeInviter.Phase
    var approving = false
    var supportsAgentAccess = false
    var refresh: () -> Void = {}
    var approve: (Bool) -> Void = { _ in }
    @State private var manageAgents = false
    var close: () -> Void = {}

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 18) { step }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer.controlSize(.large)
        }
        .padding(24)
        .frame(width: 480, height: 520)
        .disabled(approving)
        .onChange(of: phase) { manageAgents = false }
        .overlay {
            if approving {
                ProgressView("Pairing…").padding(20).glassEffect(.regular, in: .rect(cornerRadius: 20))
            }
        }
        .sensoryFeedback(.success, trigger: phase) { $1 == .done }
    }

    @ViewBuilder private var step: some View {
        switch phase {
        case .loading:
            ProgressView("Creating a code…")
        case .code(let link, let expires):
            VStack(spacing: 6) {
                Text("Pair with \(machine)").font(.title2.bold())
                Text("Scan with Camera on your phone or tablet, or choose Pair Runtime in Flowcy.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            RuntimeQRCode(link: link)
            HStack {
                Text("New code in \(expires, style: .timer)").monospacedDigit().fixedSize()
                Button("Refresh code", systemImage: "arrow.clockwise", action: refresh)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Refresh code")
            }
            .foregroundStyle(.secondary)
        case .approve(let code):
            heading("Does this code match?", icon: "iphone")
            Text(verbatim: code).font(.system(size: 40, weight: .semibold).monospacedDigit())
                .textSelection(.enabled)
            Text("Only pair if your device shows the same code. It can then open projects, change files, run tasks and approve actions on \(machine).")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if supportsAgentAccess {
                Toggle("Manage agents, skills and MCP", isOn: $manageAgents)
                Text("Allow this device to edit agents, models, avatars and memory, schedule tasks and assign subagents. Only enable this for a trusted device.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .done:
            heading("Device paired", icon: "checkmark.circle.fill")
            Text("It connects to \(machine) directly, even when this Mac is off. To change what it can do, open Paired Devices and Permissions.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            heading("Couldn’t pair a device", icon: "exclamationmark.triangle")
            Text(verbatim: message).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func heading(_ title: LocalizedStringKey, icon: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 40, weight: .medium)).foregroundStyle(ClaudeTheme.accent)
                .accessibilityHidden(true)
            Text(title).font(.title2.bold())
        }
    }

    private var footer: some View {
        HStack {
            switch phase {
            case .loading, .code:
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Spacer()
            case .approve:
                Button("Don’t Pair", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Pair Device") { approve(supportsAgentAccess && manageAgents) }.buttonStyle(.borderedProminent)
            case .done:
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            case .failed:
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Try Again", action: refresh).keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct RuntimeQRCode: View {
    let link: String
    @State private var image: NSImage?

    var body: some View {
        // Scanners need dark modules on white in either appearance.
        RoundedRectangle(cornerRadius: 12)
            .fill(.white)
            .overlay {
                if let image {
                    Image(nsImage: image).interpolation(.none).resizable().padding(14)
                        .accessibilityLabel("Pairing QR code")
                }
            }
            .frame(width: 288, height: 288)
            .onChange(of: link, initial: true) { image = BridgeQRCode.generateNSImage(from: link) }
    }
}
#endif
