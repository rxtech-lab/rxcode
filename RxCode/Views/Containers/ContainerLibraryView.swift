import SwiftUI

struct ContainerLibraryView: View {
    @Environment(ContainersModel.self) private var model
    let section: ContainersWindow.Section
    private var items: [ManagedContainerInfo] {
        model.inventory.containers.filter { $0.running == (section == .running) }
    }

    var body: some View {
        if section == .images {
            if model.inventory.images.isEmpty {
                ContentUnavailableView("No Local Images", systemImage: "square.stack.3d.up",
                    description: Text("Pull an image from Discover or open a registry reference."))
            } else {
                List(model.inventory.images) { image in
                    NavigationLink(value: ContainersModel.Page.local(image.reference)) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(image.id, systemImage: "shippingbox").font(.headline)
                            Text(image.digest).font(.caption.monospaced()).foregroundStyle(.secondary)
                            if model.inventory.containers.contains(where: { $0.needsRecreation(with: image) }) {
                                Label("Containers using a previous image", systemImage: "arrow.triangle.2.circlepath")
                                    .foregroundStyle(.orange)
                            }
                        }.padding(.vertical, 7)
                    }
                }
            }
        } else if items.isEmpty {
            ContentUnavailableView(section == .running ? "No Running Containers" : "No Stopped Containers",
                                   systemImage: section.icon, description: Text("Open a local image to run a container."))
        } else {
            List(items) { item in
                NavigationLink(value: ContainersModel.Page.container(item.id)) {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(item.id, systemImage: "cube").font(.headline)
                            Text(item.reference.id).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let image = model.inventory.image(for: item.reference), item.needsRecreation(with: image) {
                            Label("Recreate to update", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                        }
                        Text(item.state.capitalized).foregroundStyle(item.running ? .green : .secondary)
                    }.padding(.vertical, 7)
                }
            }
        }
    }
}

struct LocalImageDetail: View {
    @Environment(ContainersModel.self) private var model
    let reference: ContainerImageReference
    @State private var manifest: RegistryManifest?
    @State private var issue: String?
    @State private var checking = false

    var body: some View {
        Group {
            if let image = model.inventory.image(for: reference) {
                Form {
                    Section("Local image") {
                        LabeledContent("Reference", value: image.id)
                        LabeledContent("Digest", value: image.digest).font(.callout.monospaced())
                        LabeledContent("Platforms", value: image.platforms.joined(separator: ", "))
                        LabeledContent("Exposed ports", value: image.exposedPorts.isEmpty ? "None declared" : image.exposedPorts.joined(separator: ", "))
                    }.textSelection(.enabled)
                    Section("Registry") {
                        NavigationLink("README and versions", value: ContainersModel.Page.online(reference))
                        if !reference.pinned {
                            if checking { ProgressView("Checking tag…") }
                            else if let manifest, let digest = manifest.digest {
                                LabeledContent("Registry digest", value: digest).font(.callout.monospaced()).textSelection(.enabled)
                                if image.hasUpdate(manifest) {
                                    Button("Update Image…") { model.sheet = .action(.pull(reference)) }
                                } else {
                                    Label("Up to date", systemImage: "checkmark.circle").foregroundStyle(.green)
                                }
                            } else {
                                if let issue { Text(issue).foregroundStyle(.secondary) }
                                Button("Pull Again…") { model.sheet = .action(.pull(reference)) }
                            }
                        }
                        Button("Publish Image…") { model.sheet = .action(.publish(image, to: reference)) }
                    }
                    Section("Containers") {
                        ForEach(model.inventory.containers.filter { $0.reference == reference }) { item in
                            NavigationLink(value: ContainersModel.Page.container(item.id)) {
                                LabeledContent(item.id, value: item.needsRecreation(with: image) ? "Recreate to update" : item.state.capitalized)
                            }
                        }
                        Button("Run Container…") { model.sheet = .action(.run(image, name: "")) }
                    }
                    Button("Remove Local Image…", role: .destructive) { model.sheet = .action(.removeImage(image)) }
                }.formStyle(.grouped)
            } else {
                ContentUnavailableView("Image Unavailable", systemImage: "shippingbox")
            }
        }
        .navigationTitle(reference.title)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.refreshID) {
            guard !reference.pinned else { return }
            checking = true
            issue = nil
            manifest = nil
            defer { if !Task.isCancelled { checking = false } }
            do {
                let value = try await model.registry.manifest(reference)
                try Task.checkCancellation()
                manifest = value
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}

struct ContainerDetail: View {
    @Environment(ContainersModel.self) private var model
    let id: String

    var body: some View {
        Group {
            if let item = model.inventory.containers.first(where: { $0.id == id }) {
                let local = model.inventory.image(for: item.reference)
                let source = model.inventory.images.first { $0.digest == item.digest }
                Form {
                    Section("Container") {
                        LabeledContent("State", value: item.state.capitalized)
                        LabeledContent("Image", value: item.reference.id)
                        LabeledContent("Created from", value: item.digest).font(.callout.monospaced()).textSelection(.enabled)
                        if let local {
                            NavigationLink("View Local Image", value: ContainersModel.Page.local(local.reference))
                            if item.needsRecreation(with: local) {
                                LabeledContent("Current tag", value: local.digest).font(.callout.monospaced()).textSelection(.enabled)
                                Text(item.running ? "Stop this container and recreate it to apply the new image." :
                                     "This container still uses the previous image. Recreate it to apply the update.")
                                Button("Recreate…") { model.sheet = .action(.recreate(item, with: local, name: "")) }
                                    .disabled(item.state != "stopped")
                            }
                        }
                    }
                    Section("Networking") {
                        values("Image-exposed ports", source?.exposedPorts, empty: "None declared")
                        values("Host-published ports", item.publishedPorts, empty: "None published")
                        values("Local domain routes", item.routes, empty: "None reported")
                    }.textSelection(.enabled)
                    Section("Storage") {
                        if item.mounts.isEmpty { Text("No mounts").foregroundStyle(.secondary) }
                        ForEach(item.mounts.indices, id: \.self) { index in
                            let mount = item.mounts[index]
                            VStack(alignment: .leading, spacing: 6) {
                                LabeledContent(mount.kind, value: mount.readOnly ? "Read only" : "Read and write")
                                Text("\(mount.source) → \(mount.destination)").font(.callout.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                    Section("Actions") {
                        if item.running {
                            Button("Stop…") { model.sheet = .action(.stop(item)) }
                        } else if item.state == "stopped" {
                            Button("Start…") { model.sheet = .action(.start(item)) }
                            Button("Delete Container…", role: .destructive) { model.sheet = .action(.delete(item)) }
                        }
                    }
                }.formStyle(.grouped)
            } else {
                ContentUnavailableView("Container Unavailable", systemImage: "cube")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).navigationTitle(id)
    }

    private func values(_ title: String, _ values: [String]?, empty: String) -> some View {
        LabeledContent(title, value: values.map { $0.isEmpty ? empty : $0.joined(separator: "\n") } ?? "Unavailable")
    }
}
