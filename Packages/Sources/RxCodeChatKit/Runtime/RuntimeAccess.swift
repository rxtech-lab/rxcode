import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct RuntimeAccess: View {
    let machine: ExecutionMachine
    private let directory = RuntimeDirectory.shared
    @State private var devices: [String: Set<RuntimePermission>] = [:]
    @State private var local: String?
    @State private var error: String?
    @State private var revision = 0
    @State private var busy = true
    @State private var inviting = false

    var body: some View {
        Group {
            if let error {
                ContentUnavailableView {
                    Label("Unable to load paired devices", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: error)
                } actions: {
                    Button("Try Again") { revision += 1 }
                }
            } else if let local {
                RuntimeAccessContent(machine: machine, local: local, devices: devices, invite: invite)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Device Access")
        .disabled(busy)
        .overlay {
            if busy {
                ProgressView("Loading devices…").padding(20).glassEffect(.regular, in: .rect(cornerRadius: 20))
            }
        }
        #if os(macOS)
        .sheet(isPresented: $inviting, onDismiss: { revision += 1 }) {
            RuntimeInviteSheet(machine: machine)
        }
        #endif
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .task(id: revision) {
            busy = true
            error = nil
            defer { busy = false }
            do {
                let id = try directory.identity(machine.id).id
                let reply = try await directory.request(.devices, on: machine)
                try Task.checkCancellation()
                guard let devices = reply.devices, !devices.isEmpty else {
                    throw RuntimeFailure("The runtime returned no paired devices.")
                }
                local = id
                self.devices = devices
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private var invite: (() -> Void)? {
        #if os(macOS)
        guard directory.statuses[machine.id]?.allows(.invites) == true,
              directory.routes[machine.id] != nil else { return nil }
        return { inviting = true }
        #else
        nil
        #endif
    }
}

struct RuntimeAccessContent: View {
    let machine: ExecutionMachine
    let local: String
    let devices: [String: Set<RuntimePermission>]
    var invite: (() -> Void)?
    @State private var copied = false

    var body: some View {
        let others = devices.filter { $0.key != local }.sorted { $0.key < $1.key }
        Form {
            Section { runtimeHeader }

            if let permissions = devices[local] {
                Section("This Device") {
                    HStack {
                        device(local, symbol: localSymbol, permissions: permissions)
                        Button {
                            copyToClipboard(local, feedback: $copied)
                        } label: {
                            Label("Copy Full Device ID", systemImage: "doc.on.doc")
                                .labelStyle(.iconOnly)
                                #if os(iOS)
                                .frame(width: 44, height: 44).contentShape(.rect)
                                #endif
                        }
                        .buttonStyle(.borderless)
                        .help("Copy full device ID")
                    }
                }
            }

            if !others.isEmpty {
                Section {
                    ForEach(others, id: \.key) { key, permissions in
                        NavigationLink {
                            RuntimePermissions(machine: machine, key: key, permissions: permissions)
                        } label: {
                            HStack {
                                device(key, symbol: "key", permissions: permissions)
                                #if os(macOS)
                                Text("Manage").foregroundStyle(.secondary)
                                #endif
                            }
                        }
                        .accessibilityHint("Edit permissions or revoke access")
                    }
                } header: {
                    Text("Other Devices")
                } footer: {
                    Text("Select a device to change its permissions or revoke access.")
                        #if os(macOS)
                        .font(.callout).foregroundStyle(.secondary)
                        #endif
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
        .overlay {
            if copied {
                Label("Device ID copied", systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule).allowsHitTesting(false)
            }
        }
        .sensoryFeedback(.success, trigger: copied) { $1 }
    }

    private var runtimeHeader: some View {
        HStack(spacing: 14) {
            RuntimeIcon(symbol: "server.rack", size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: machine.name).font(.title2.weight(.semibold))
                Group {
                    if devices.count == 1 {
                        Text("1 paired device")
                    } else {
                        Text("\(devices.count) paired devices")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let invite {
                Button("Pair Device…", systemImage: "qrcode", action: invite)
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }
        .padding(.vertical, 6)
    }

    private var localSymbol: String {
        #if os(macOS)
        "desktopcomputer"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #endif
    }

    private func device(_ key: String, symbol: String, permissions: Set<RuntimePermission>) -> some View {
        let prefix = key.prefix(16)
        let shortID = stride(from: 0, to: prefix.count, by: 4)
            .map { prefix.dropFirst($0).prefix(4) }.joined(separator: " ")
        return HStack(spacing: 12) {
            RuntimeIcon(symbol: symbol, size: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: shortID)
                    .font(.body.monospaced().weight(.medium))
                    .accessibilityLabel("Device ID starting with \(shortID)")
                Group {
                    if permissions.isSuperset(of: RuntimePermission.allCases) {
                        Label("Full access", systemImage: "checkmark.shield.fill")
                            .foregroundStyle(ClaudeTheme.statusSuccess)
                    } else if permissions.isEmpty {
                        Text("No permissions")
                    } else {
                        Text("\(permissions.count) of \(RuntimePermission.allCases.count) permissions")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

private struct RuntimePermissions: View {
    @Environment(\.dismiss) var dismiss
    let machine: ExecutionMachine
    let key: String
    @State var permissions: Set<RuntimePermission>
    @State private var revoking = false
    @State private var busy = false
    @State private var error: String?

    private func title(_ permission: RuntimePermission) -> String {
        switch permission {
        case .status: "View status"
        case .projects: "Access projects"
        case .modify: "Modify projects"
        case .execute: "Execute tasks"
        case .approve: "Approve actions"
        case .agents: "Manage agents, skills and MCP"
        case .previews: "Open previews"
        case .maintenance: "Manage runtime"
        case .devices: "Manage devices and their permissions"
        }
    }

    var body: some View {
        Form {
            Section(machine.name) {
                Text(key).font(.caption.monospaced()).textSelection(.enabled)
            }
            Section("Permissions") {
                ForEach(RuntimePermission.allCases, id: \.self) { permission in
                    Toggle(
                        title(permission),
                        isOn: Binding(
                            get: { permissions.contains(permission) },
                            set: { enabled in
                                if enabled { permissions.insert(permission) } else { permissions.remove(permission) }
                            }))
                }
            }
            Section {
                Text(
                    "Execution and agent configuration can run programs as the Linux account. Grant these permissions only to trusted devices."
                )
                Button("Revoke Access", role: .destructive) { revoking = true }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Device Permissions")
        .sensoryFeedback(.selection, trigger: permissions)
        .sensoryFeedback(.warning, trigger: revoking) { $1 }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { perform(.grant(key, permissions)) }.disabled(busy)
            }
        }
        .disabled(busy)
        .overlay { if busy { ProgressView("Updating \(machine.name)…").padding().background(.regularMaterial) } }
        .confirmationDialog(
            "Revoke access for \(key.prefix(16)) on \(machine.name)?", isPresented: $revoking, titleVisibility: .visible
        ) {
            Button("Revoke Access", role: .destructive) { perform(.revoke(key)) }
        }
        .alert("Access update failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
    }

    private func perform(_ command: RuntimeCommand) {
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await RuntimeDirectory.shared.request(command, on: machine)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
