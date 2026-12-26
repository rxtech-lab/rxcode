import RuntimeProtocol
import SwiftUI

struct RuntimeAccess: View {
    let machine: ExecutionMachine
    private let directory = RuntimeDirectory.shared
    @State private var devices: [String: Set<RuntimePermission>] = [:]
    @State private var local: String?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        List {
            Section("Paired with \(machine.name)") {
                ForEach(devices.keys.sorted(), id: \.self) { key in
                    if key == local {
                        LabeledContent("This device", value: String(key.prefix(16)))
                    } else {
                        NavigationLink {
                            RuntimePermissions(machine: machine, key: key, permissions: devices[key] ?? [])
                        } label: {
                            Label(String(key.prefix(16)), systemImage: "key").font(.body.monospaced())
                        }
                    }
                }
            }
        }
        .navigationTitle("Device Access")
        .task {
            busy = true
            defer { busy = false }
            do {
                local = try directory.identity(machine.id).id
                devices = try await directory.request(.devices, on: machine).devices ?? [:]
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .overlay { if busy { ProgressView() } }
        .alert(
            "Unable to load paired devices",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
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
