import RxCodeChatKit
import RxMobilePairing
import SwiftUI

/// A remote runtime has its own connection and permissions. Opening one must
/// leave the Mac and its mirrored projects selected in the sync client.
struct MobilePairedComputersView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    var onSelect: ((PairedDesktop) async -> Void)?
    var onPair: (() -> Void)?
    var embedded = false
    var runtimes: () -> [RemoteAgents.Machine] = { RemoteAgents.machines }

    @State private var selectedRuntime: RemoteAgents.Machine?
    @State private var renamingRuntime: RemoteAgents.Machine?
    @State private var renaming: PairedDesktop?
    @State private var removing: PairedDesktop?
    @State private var name = ""
    @State private var activity: LocalizedStringKey?
    @State private var notice: LocalizedStringKey?

    var body: some View {
        let machines = runtimes()
        AgentPageNavigation(embedded: embedded) {
            List {
                ForEach(state.pairedDesktops) { desktop in
                    macRow(desktop)
                }
                ForEach(machines) { machine in
                    runtimeRow(machine)
                }
                if let onPair {
                    Button("Pair Runtime", systemImage: "plus") {
                        MobileHaptics.buttonTap()
                        onPair()
                    }
                }
            }
            .overlay {
                if state.pairedDesktops.isEmpty && machines.isEmpty && onPair == nil {
                    ContentUnavailableView("No Paired Runtimes", systemImage: "desktopcomputer",
                        description: Text("Choose Pair Runtime in the workspace menu to connect a Mac or server."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Paired Runtimes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { MobileHaptics.buttonTap(); dismiss() }
                    }
                }
            }
        }
        .disabled(activity != nil)
        .overlay {
            if let activity {
                ProgressView(activity).padding(20).glassEffect(.regular, in: .rect(cornerRadius: 20))
            } else if let notice {
                Label(notice, systemImage: "checkmark.circle.fill").padding().glassEffect()
                    .allowsHitTesting(false)
            }
        }
        .task(id: notice) {
            guard notice != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            notice = nil
        }
        .task(id: machines.map(\.id)) { await RemoteAgents.refresh() }
        .fullScreenCover(item: $selectedRuntime) { MobileRuntimeWorkspace($0) }
        .sheet(item: $renamingRuntime) { machine in
            machine.renameSheet {
                notice = "Runtime renamed"
                MobileHaptics.connected()
            }
        }
        .alert("Rename Mac", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                guard let renaming else { return }
                state.renamePairedDesktop(renaming, to: name)
                notice = "Mac renamed"
                MobileHaptics.connected()
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("Remove pairing?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { desktop in
            Button("Remove Pairing", role: .destructive) {
                perform("Removing pairing…", success: "Pairing removed") {
                    await state.removePairedDesktop(desktop)
                }
            }
        } message: { desktop in
            Text("This removes \(desktop.displayName) from this device. You can pair it again later.")
        }
    }

    private func runtimeRow(_ machine: RemoteAgents.Machine) -> some View {
        HStack {
            Button {
                MobileHaptics.buttonTap()
                selectedRuntime = machine
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "server.rack").frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(machine.name)
                        Text(machine.isConnected ? "Remote · Online" : "Remote · Offline")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("select-paired-runtime-\(machine.id)")
            Button {
                MobileHaptics.buttonTap()
                renamingRuntime = machine
            } label: {
                Image(systemName: "pencil.circle").frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Rename Runtime")
            .accessibilityValue(machine.name)
            .accessibilityIdentifier("rename-paired-runtime-\(machine.id)")
        }
    }

    @ViewBuilder private func macRow(_ desktop: PairedDesktop) -> some View {
        let active = desktop.id == state.activePairedDesktop?.id
        let row = HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(desktop.displayName)
                if active {
                    let route = state.activeConnectionRoute
                    Label(route.title, systemImage: route.systemImage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(MobileConnectionPathBadge.tint(for: route))
                        .accessibilityIdentifier("paired-computer-connection-route")
                    if case .relay = route {
                        RelayStatusLabel(endpoint: state.relayURL)
                            .id(state.relayURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let relay = desktop.relayDisplayName {
                    Text(relay).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if active {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .accessibilityLabel("Active Mac")
            }
        }.contentShape(Rectangle())

        if let onSelect {
            Button {
                perform("Opening Mac…") { await onSelect(desktop) }
            } label: { row }
            .buttonStyle(.plain)
            .accessibilityIdentifier("select-paired-mac-\(desktop.displayName)")
            .accessibilityAddTraits(active ? .isSelected : [])
        } else {
            HStack {
                row
                Menu("Manage Mac", systemImage: "ellipsis.circle") {
                    if !active {
                        Button("Use This Mac", systemImage: "desktopcomputer") {
                            perform("Switching Mac…", success: "Active Mac updated") {
                                await state.switchPairedDesktop(desktop)
                            }
                        }
                    }
                    Button("Rename", systemImage: "pencil") {
                        MobileHaptics.buttonTap()
                        name = desktop.displayName
                        renaming = desktop
                    }
                    Button("Remove Pairing", systemImage: "trash", role: .destructive) {
                        MobileHaptics.buttonTap()
                        removing = desktop
                    }
                }.labelStyle(.iconOnly)
            }
        }
    }

    private func perform(_ message: LocalizedStringKey, success: LocalizedStringKey? = nil,
                         action: @escaping @MainActor () async -> Void) {
        MobileHaptics.buttonTap()
        activity = message
        Task {
            await action()
            activity = nil
            notice = success
            MobileHaptics.connected()
        }
    }
}
