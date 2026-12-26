import RxCodeCore
import SwiftUI

/// The setup guide and the server editor share selection and validation.
struct RelaySelection {
    enum Source: Hashable {
        case saved(UUID)
        case hosted(String)
        case custom
    }

    var source: Source
    var name = ""
    var address = ""

    init(presets: [RelayPreset], preferred: SavedRelayServer? = nil) {
        if let preferred {
            source = .saved(preferred.id)
        } else if let preset = presets.first(where: { $0.recommended == true }) ?? presets.first {
            source = .hosted(preset.id)
        } else {
            source = .custom
        }
    }

    var validAddress: Bool {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["ws", "wss"].contains(scheme),
              url.host?.isEmpty == false else { return false }
        return true
    }

    func server(presets: [RelayPreset], saved: [SavedRelayServer]) -> SavedRelayServer? {
        let candidate: SavedRelayServer
        switch source {
        case .saved(let id):
            return saved.first { $0.id == id }
        case .hosted(let id):
            guard let preset = presets.first(where: { $0.id == id }) else { return nil }
            candidate = SavedRelayServer(name: preset.name, url: preset.url)
        case .custom:
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, validAddress else { return nil }
            candidate = SavedRelayServer(name: name, url: address.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // A saved address must use its original ID, even if the server is off.
        return saved.first { MobileSyncService.normalize($0.url) == MobileSyncService.normalize(candidate.url) } ?? candidate
    }
}

struct RelayServerFields: View {
    @Binding var selection: RelaySelection
    let presets: [RelayPreset]
    let saved: [SavedRelayServer]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !presets.isEmpty || !saved.isEmpty {
                Picker("Server", selection: $selection.source) {
                    ForEach(saved) { server in
                        Text(server.name).tag(RelaySelection.Source.saved(server.id))
                    }
                    ForEach(presets) { preset in
                        if !saved.contains(where: { MobileSyncService.normalize($0.url) == MobileSyncService.normalize(preset.url) }) {
                            Text(preset.recommended == true ? "\(preset.name) (Recommended)" : preset.name)
                                .tag(RelaySelection.Source.hosted(preset.id))
                        }
                    }
                    Text("Use my own server…").tag(RelaySelection.Source.custom)
                }
            }
            if selection.source == .custom {
                TextField("Server name", text: $selection.name)
                TextField("Server address", text: $selection.address, prompt: Text("wss://relay.example.com"))
                if !selection.address.isEmpty && !selection.validAddress {
                    Text("Enter a server address starting with wss:// or ws://.")
                        .font(.callout)
                        .foregroundStyle(ClaudeTheme.statusError)
                }
            } else if let server = selection.server(presets: presets, saved: saved) {
                Text(server.displayHost ?? server.url)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .textFieldStyle(.roundedBorder)
    }
}

struct RelayServerEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var sync: MobileSyncService
    let catalog: RelayPresetCatalog
    let existingServer: SavedRelayServer?
    @State private var selection: RelaySelection

    init(sync: MobileSyncService, catalog: RelayPresetCatalog, existingServer: SavedRelayServer?) {
        self.sync = sync
        self.catalog = catalog
        self.existingServer = existingServer
        var draft = RelaySelection(presets: catalog.presets)
        if let existingServer {
            draft.source = .custom
            draft.name = existingServer.name
            draft.address = existingServer.url
        }
        _selection = State(initialValue: draft)
    }

    private var duplicate: Bool {
        guard let server = selection.server(presets: catalog.presets, saved: sync.savedRelayServers) else { return false }
        return server.id != existingServer?.id && sync.savedRelayServers.contains { $0.id == server.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(existingServer == nil ? "Add relay server" : "Edit relay server")
                .font(.title2.bold())
            RelayServerFields(selection: $selection, presets: catalog.presets, saved: [])
            if duplicate {
                Text("This server is already saved.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                Button(existingServer == nil ? "Add" : "Save") {
                    guard let server = selection.server(presets: catalog.presets, saved: []) else { return }
                    save(server)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(duplicate || selection.server(presets: catalog.presets, saved: []) == nil)
            }
        }
        .padding(24)
        .frame(width: 420, height: 300)
    }

    private func save(_ server: SavedRelayServer) {
        if var existing = existingServer {
            let changed = existing.url != server.url
            existing.name = server.name
            existing.url = server.url
            sync.updateRelayServer(existing)
            if changed && existing.isEnabled {
                Task {
                    await sync.stopRelayServer(existing)
                    await sync.startRelayServer(existing)
                }
            }
        } else {
            sync.addRelayServer(server)
            Task { await sync.startRelayServer(server) }
        }
    }
}
