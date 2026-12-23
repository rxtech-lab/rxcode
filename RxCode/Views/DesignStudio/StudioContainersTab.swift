import SwiftUI

struct StudioContainersTab: View {
    let scope: StudioServiceScope
    private let services = StudioContainers.shared
    @State private var configs: [StudioContainer] = []
    @State private var inventory = ContainerInventory()
    @State private var online: Bool?
    @State private var ready: Set<UUID> = []
    @State private var adding = false
    @State private var removing: StudioContainer?
    @State private var logs: ManagedContainerInfo?
    @State private var busy: String?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(online == true ? "Apple container · Online" : "Apple container", systemImage: "shippingbox")
                    .font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }.labelStyle(.iconOnly)
            }.padding(12)
            Divider()
            if online == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if online != true {
                ContentUnavailableView("Runtime Unavailable", systemImage: "shippingbox",
                    description: Text("Install and start Apple container in the IDE’s Containers window, then refresh. Your other test services remain available."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(configs) { config in row(config) }
                    .overlay {
                        if configs.isEmpty {
                            ContentUnavailableView("No Containers", systemImage: "shippingbox",
                                description: Text(inventory.images.isEmpty
                                    ? "Pull an image in the IDE’s Containers window, then refresh."
                                    : "Configure a local image, port and persistent volume for this plan."))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                Divider()
                HStack {
                    Button("Configure Service…", systemImage: "plus") { adding = true }
                        .buttonStyle(.borderedProminent).disabled(inventory.images.isEmpty)
                    Spacer()
                }.padding(12)
            }
        }
        .disabled(busy != nil)
        .overlay { if let busy { ProgressView(busy).padding().glassEffect() } }
        .task {
            repeat {
                if busy == nil { await refresh() }
                try? await Task.sleep(for: .seconds(5))
            } while !Task.isCancelled && online == true
        }
        .sheet(isPresented: $adding) {
            StudioContainerSheet(images: inventory.images) { config in
                try await services.add(config, in: scope)
                await refresh()
            }
        }
        .sheet(item: $logs) { item in
            NavigationStack {
                ContainerLogs(item: item, inspection: ContainerInspection(.container(item.id, .logs)))
                    .navigationTitle("Container Logs")
                    .toolbar { Button("Done") { logs = nil } }
            }.frame(width: 720, height: 500)
        }
        .confirmationDialog("Remove service and delete its files?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { config in
            Button("Remove and Delete Files", role: .destructive) { run(.remove, config) }
        } message: { config in Text("This permanently deletes \(config.name) and its saved volume. Stop it instead to keep the files.") }
        .alert("Containers", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func row(_ config: StudioContainer) -> some View {
        let item = config.instance(in: inventory)
        let running = item?.running == true
        let status = ready.contains(config.id) ? "Ready" : running ? "Waiting for port" : "Stopped"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(config.name).font(.headline)
                Spacer()
                Text(status).foregroundStyle(ready.contains(config.id) ? Color.green : .secondary)
            }
            Text(verbatim: "\(config.image) · 127.0.0.1:\(config.host) → \(config.guest)")
                .font(.caption.monospaced()).textSelection(.enabled)
            HStack {
                Button("Start") { run(.start, config) }.disabled(running)
                Button("Stop") { run(.stop, config) }.disabled(!running)
                Button("Restart") { run(.restart, config) }.disabled(!running)
                Button("Logs") { logs = item }.disabled(item == nil)
                Spacer()
                Button("Remove", systemImage: "trash", role: .destructive) { removing = config }
                    .labelStyle(.iconOnly).disabled(running)
            }.controlSize(.small)
        }.padding(.vertical, 8)
    }

    private func refresh() async {
        guard await ContainerSystem().status()?.running == true else { online = false; return }
        do {
            configs = try await services.list(scope)
            inventory = try await services.lifecycle.inventory()
            ready = Set(await services.ready(configs, inventory: inventory).map(\.id))
            online = true
        } catch { online = false; self.error = error.localizedDescription }
    }

    private func run(_ command: StudioContainers.Command, _ config: StudioContainer) {
        busy = command.rawValue + " " + config.name + "…"
        Task {
            defer { busy = nil }
            do { try await services.run(command, id: config.id, in: scope) }
            catch { self.error = error.localizedDescription }
            await refresh()
        }
    }
}

private struct StudioContainerSheet: View {
    let images: [LocalContainerImage]
    let save: (StudioContainer) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var image = ""
    @State private var local = ""
    @State private var guest = ""
    @State private var destination = "/data"
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Service name", text: $name)
                Picker("Local image", selection: $image) {
                    Text("Choose Image").tag("")
                    ForEach(images) { Text($0.id).tag($0.id) }
                }
                TextField("Local TCP port", text: $local)
                TextField("Container TCP port", text: $guest)
                TextField("Persistent data path", text: $destination)
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle("Configure Service")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        busy = true
                        Task {
                            defer { busy = false }
                            do {
                                try await save(.init(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                                     image: image, host: UInt16(local) ?? 0, guest: UInt16(guest) ?? 0,
                                                     destination: destination))
                                dismiss()
                            } catch { failure = error.localizedDescription }
                        }
                    }.disabled(image.isEmpty || name.isEmpty)
                }
            }
        }.frame(width: 460, height: 380).disabled(busy)
            .overlay { if busy { ProgressView().padding().glassEffect() } }
    }
}
