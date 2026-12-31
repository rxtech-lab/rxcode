import RxCodeCore
import SwiftUI

func containerBytes(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
}

struct ContainerLibraryView: View {
    @Environment(ContainersModel.self) private var model
    let section: ContainersWindow.Section
    @State private var query = ""
    private var monitor: ContainerMonitor { model.monitor }

    private var items: [ManagedContainerInfo] {
        model.inventory.containers.filter { $0.running == (section == .running) }
    }
    private var subtitle: String {
        switch section {
        case .images: "\(model.inventory.images.count) \(model.isRemote ? "remote" : "local") references"
        case .volumes: "\(model.inventory.volumes.count) named volumes"
        case .running: monitor.issue ?? "\(items.count) active containers · Live usage"
        default: "\(items.count) inactive containers"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ContainerHeading(icon: section.icon, title: model.isRemote && section == .images ? "Images" : section.rawValue, subtitle: subtitle) {
                ContainerSearch(prompt: "Filter \(section.rawValue.lowercased())", query: $query).frame(maxWidth: 220)
                if section == .volumes && model.canMutate {
                    Button("Create…", systemImage: "plus") { model.sheet = .action(.createVolume("")) }
                        .buttonStyle(.borderedProminent).disabled(model.inventory.volumeError != nil)
                } else if section == .images && (!model.isRemote || model.canMutate) {
                    Button("Open Reference…", systemImage: "plus") { model.sheet = .reference }
                }
            }
            ClaudeThemeDivider()
            Group {
                if section == .images { images }
                else if section == .volumes { volumes }
                else { containers }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .listStyle(.inset)
        }
        .onChange(of: section) { query = "" }
    }

    private func matches(_ value: String) -> Bool {
        query.isEmpty || value.localizedCaseInsensitiveContains(query)
    }

    @ViewBuilder private var images: some View {
        let rows = model.inventory.images.filter { matches($0.id) || matches($0.digest) }
        if model.inventory.images.isEmpty {
            ContentUnavailableView(model.isRemote ? "No Images" : "No Local Images", systemImage: section.icon,
                                   description: Text(model.isRemote
                                                     ? "No Docker images were found on \(model.targetName)."
                                                     : "Pull an image from Discover or open a registry reference."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty { ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, maxHeight: .infinity) }
        else {
            List(rows) { image in
                ContainerRow(page: .local(image.reference), icon: "shippingbox", name: image.reference.title,
                             subtitle: ([String(image.digest.prefix(19))] + image.platforms).joined(separator: "  ·  ")) {
                    if !model.isRemote, model.inventory.containers.contains(where: { $0.needsRecreation(with: image) }) {
                        Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(ClaudeTheme.statusWarning)
                            .help("Containers using a previous image")
                    }
                    ContainerBadge(text: image.reference.pinned ? "Pinned" : image.reference.version, color: ClaudeTheme.accent)
                        .frame(maxWidth: 145, alignment: .trailing)
                } actions: { ContainerImageCommands(image: image) }
            }
        }
    }

    @ViewBuilder private var containers: some View {
        let rows = items.filter { matches($0.id) || matches($0.imageDisplayName) }
        if items.isEmpty {
            ContentUnavailableView(section == .running ? "No Running Containers" : "No Stopped Containers",
                                   systemImage: section.icon,
                                   description: Text(model.isRemote
                                                     ? "No matching Docker containers on \(model.targetName)."
                                                     : "Open a local image to run a container."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty { ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, maxHeight: .infinity) }
        else {
            List(rows) { item in
                ContainerRow(page: .container(item.id), icon: "cube", color: item.running ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary,
                             name: item.id, subtitle: item.imageDisplayName) {
                    if !model.isRemote, let image = model.inventory.image(for: item.reference), item.needsRecreation(with: image) {
                        Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(ClaudeTheme.statusWarning).help("Recreate to update")
                    }
                    ContainerRowStatus(item: item)
                } actions: { ContainerCommands(item: item) }
            }
        }
    }

    @ViewBuilder private var volumes: some View {
        let rows = model.inventory.volumes.filter { matches($0.name) }
        if let error = model.inventory.volumeError {
            ContentUnavailableView("Volumes Unavailable", systemImage: section.icon, description: Text(error))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.inventory.volumes.isEmpty {
            ContentUnavailableView("No Volumes", systemImage: section.icon,
                                   description: Text("Create a volume to keep data across container replacements."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty { ContentUnavailableView.search(text: query).frame(maxWidth: .infinity, maxHeight: .infinity) }
        else {
            List(rows) { volume in
                let used = !model.inventory.users(of: volume).isEmpty
                ContainerRow(page: .volume(volume.name), icon: section.icon, color: ClaudeTheme.statusRunning, name: volume.name,
                             subtitle: [volume.driver, volume.format].compactMap { $0 }.joined(separator: " · ")) {
                    if let size = volume.sizeInBytes { Text(containerBytes(size)).foregroundStyle(ClaudeTheme.textSecondary) }
                    ContainerBadge(text: used ? "In use" : "Unused", color: used ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
                } actions: {
                    Button("Inspect") { model.inspect(.volume(volume.name)) }
                    ContainerCopy(label: "Copy Name", value: volume.name)
                    if model.canMutate {
                        Button("Delete…", role: .destructive) { model.sheet = .action(.deleteVolume(volume)) }.disabled(used)
                    }
                }
            }
        }
    }
}

struct ContainerVolumeDetail: View {
    @Environment(ContainersModel.self) private var model
    let name: String
    var body: some View {
        Group {
            if let volume = model.inventory.volumes.first(where: { $0.name == name }) {
                let users = model.inventory.users(of: volume)
                VStack(spacing: 0) {
                    ContainerHeading(icon: "externaldrive", title: name, subtitle: users.isEmpty ? "Unused" : "In use") {
                        if model.canMutate {
                            Button("Delete…", role: .destructive) { model.sheet = .action(.deleteVolume(volume)) }
                                .disabled(!users.isEmpty)
                        }
                    }
                    ClaudeThemeDivider()
                    Form {
                        Section("Storage") {
                            LabeledContent("Driver", value: volume.driver ?? "—")
                            LabeledContent("Format", value: volume.format ?? "—")
                            LabeledContent("Capacity", value: volume.sizeInBytes.map(containerBytes) ?? "—")
                            LabeledContent("Created", value: volume.creationDate ?? "—")
                        }.textSelection(.enabled)
                        Section("Container mounts") {
                            if users.isEmpty { Text("No containers use this volume.").foregroundStyle(ClaudeTheme.textSecondary) }
                            ForEach(users) { item in
                                let mounts = item.mounts.filter { $0.kind == "Named volume" && $0.source == name }
                                Button { model.inspect(.container(item.id), related: true) } label: {
                                    LabeledContent(item.id, value: mounts.map {
                                        $0.destination + ($0.readOnly ? " (read only)" : "")
                                    }.joined(separator: "\n"))
                                }
                            }
                        }
                    }.formStyle(.grouped)
                }
            } else { ContentUnavailableView("Volume Unavailable", systemImage: "externaldrive") }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
