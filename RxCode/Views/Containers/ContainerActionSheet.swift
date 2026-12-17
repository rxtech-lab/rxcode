import SwiftUI

struct ContainerActionSheet: View {
    @Environment(ContainersModel.self) private var model
    let action: ContainerAction
    @State private var input = ""
    @State private var confirming = false

    private var resolved: ContainerAction? {
        switch action {
        case .run(let image, _):
            return AppleContainerLifecycle.validName(input) ? .run(image, name: input) : nil
        case let .recreate(item, image, _):
            guard AppleContainerLifecycle.validName(input), input != item.id else { return nil }
            return .recreate(item, with: image, name: input)
        case .publish(let image, _):
            guard let target = ContainerImageReference(input), !target.pinned else { return nil }
            return .publish(image, to: target)
        default: return action
        }
    }

    private var destructive: Bool {
        switch action {
        case .delete, .removeImage: true
        default: false
        }
    }

    var body: some View {
        Form {
            if let error = model.runtimeError {
                Section("Runtime unavailable") {
                    Text(error).textSelection(.enabled)
                    Link("Apple Container Setup", destination: URL(string: "https://github.com/apple/container#get-started")!)
                    Button("Retry") { Task { await model.refresh() } }
                }
            }
            switch action {
            case .pull(let reference):
                Section("Registry image") {
                    LabeledContent("Reference", value: reference.id)
                    if let image = model.inventory.image(for: reference) {
                        LabeledContent("Local digest", value: image.digest).font(.callout.monospaced())
                    }
                    Text("Pulling a tag replaces its local image reference. Existing containers keep their original image until you explicitly recreate them.")
                }
            case .removeImage(let image):
                imageDetails(image)
                Text("Remove this reference from this Mac. Remote tags and volumes are unchanged.")
            case .publish(let image, _):
                imageDetails(image)
                Section {
                    TextField("Destination", text: $input, prompt: Text("registry.example.com/team/app:1.0"))
                    if case let .publish(_, target) = resolved {
                        LabeledContent("Push to", value: target.id)
                    }
                } footer: {
                    Text("Uses Apple container’s registry login. A new local tag is kept even if the push fails.")
                }
            case .run(let image, _):
                imageDetails(image)
                nameField
                Text("Run detached with the image’s default command and no published host ports.")
            case let .recreate(item, image, _):
                Section("Replace \(item.id)") {
                    Text("Create a stopped container using the new image defaults. The original stays intact for rollback.")
                    Label("The writable layer, custom commands, environment, resource settings, networks, and routes are not copied.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                Section {
                    LabeledContent("Image", value: item.reference.id)
                    digestRow("Original digest", item.digest)
                    digestRow("New digest", image.digest)
                }
                nameField
                if !item.mounts.isEmpty || !item.mappings.isEmpty {
                    Section("Reused resources") {
                        ForEach(item.mounts.indices, id: \.self) { index in
                            let mount = item.mounts[index]
                            LabeledContent(mount.readOnly ? "Read only" : "Read and write",
                                           value: "\(mount.source) → \(mount.destination)")
                        }
                        ForEach(item.publishedPorts, id: \.self) { LabeledContent("Published port", value: $0) }
                    }
                }
            case .delete(let item):
                instanceDetails(item)
                Text("Deletes this container and its writable layer. Named volumes and bind mount sources remain.")
            case .stop(let item), .start(let item):
                instanceDetails(item)
                Text(item.running ? "Stop the running process in this container." : "Start with the original image and launch settings.")
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action.title, role: destructive ? .destructive : nil) {
                    guard let resolved else { return }
                    switch resolved {
                    case .delete, .removeImage, .publish, .recreate: confirming = true
                    default: model.perform(resolved)
                    }
                }.disabled(resolved == nil || model.runtimeError != nil)
            }
        }
        .confirmationDialog("\(action.title)?", isPresented: $confirming, titleVisibility: .visible) {
            Button(action.title, role: destructive ? .destructive : nil) {
                if let resolved { model.perform(resolved) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            switch resolved {
            case .publish(_, let target): Text("Push to \(target.id)? This can replace a remote tag.")
            case .delete(let item): Text("Permanently delete \(item.id) and its writable layer?")
            case .removeImage(let image): Text("Remove \(image.id) from this Mac?")
            case .recreate(let item, _, let name): Text("Create \(name) from the new image and keep \(item.id) stopped?")
            default: EmptyView()
            }
        }
    }

    private var nameField: some View {
        Section {
            TextField("New name", text: $input, prompt: Text("my-container"))
        } footer: {
            Text("Use 2–63 letters, digits, dots, underscores or hyphens. Start with a letter or digit.")
        }
    }

    private func digestRow(_ label: String, _ digest: String) -> some View {
        LabeledContent(label) {
            Text(digest).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled).help(digest)
        }
    }

    private func imageDetails(_ image: LocalContainerImage) -> some View {
        Section("Local image") {
            LabeledContent("Reference", value: image.id)
            digestRow("Digest", image.digest)
        }
    }

    private func instanceDetails(_ item: ManagedContainerInfo) -> some View {
        Section("Container") {
            LabeledContent("Name", value: item.id)
            LabeledContent("Image", value: item.reference.id)
            digestRow("Digest", item.digest)
        }
    }
}
