import RxCodeCore
import SwiftUI

struct LocalImageDetail: View {
    @Environment(ContainersModel.self) private var model
    let reference: ContainerImageReference
    @State private var manifest: RegistryManifest?
    @State private var issue: String?
    @State private var checking = false

    var body: some View {
        Group {
            if let image = model.inventory.image(for: reference) {
                VStack(spacing: 0) {
                    ContainerHeading(icon: "shippingbox", title: reference.title, subtitle: reference.version) {
                        if !model.isRemote {
                            Button("Run…", systemImage: "play.fill") { model.sheet = .action(.run(image, name: "")) }
                                .buttonStyle(.borderedProminent)
                        }
                        Menu("Actions", systemImage: "ellipsis") { ContainerImageCommands(image: image) }
                            .labelStyle(.iconOnly).fixedSize()
                    }
                    ClaudeThemeDivider()
                    Form {
                        Section(model.isRemote ? "Image on \(model.targetName)" : "Local image") {
                            LabeledContent("Reference", value: image.id)
                            LabeledContent("Digest", value: image.digest).font(.callout.monospaced())
                            if !image.platforms.isEmpty {
                                LabeledContent(model.isRemote ? "Size" : "Platforms", value: image.platforms.joined(separator: ", "))
                            }
                            if !model.isRemote {
                                LabeledContent("Exposed ports", value: image.exposedPorts.isEmpty ? "None declared" : image.exposedPorts.joined(separator: ", "))
                            }
                        }.textSelection(.enabled)
                        Section(model.isRemote ? "Tags for this digest" : "Local tags for this digest") {
                            ForEach(model.inventory.tags(for: image)) { tag in
                                if tag.id == image.id {
                                    Label(tag.id, systemImage: "tag.fill").textSelection(.enabled)
                                } else {
                                    Button(tag.id) { model.inspect(.local(tag.reference), related: true) }
                                }
                            }
                            if !model.isRemote {
                                Button("Add Local Tag…") { model.sheet = .action(.tag(image, as: reference)) }
                            }
                            Button("Browse Registry Tags") { model.inspect(.tags(reference), related: true) }
                        }
                        Section("Registry") {
                            Button("README and versions") { model.inspect(.online(reference), related: true) }
                            if !reference.pinned {
                                if checking { ProgressView("Checking tag…") }
                                else if let manifest, let digest = manifest.digest {
                                    LabeledContent("Registry digest", value: digest).font(.callout.monospaced()).textSelection(.enabled)
                                    if image.hasUpdate(manifest) {
                                        if model.canMutate {
                                            Button("Update Image…") { model.sheet = .action(.pull(reference)) }
                                        }
                                    } else {
                                        Label("Up to date", systemImage: "checkmark.circle").foregroundStyle(ClaudeTheme.statusSuccess)
                                    }
                                } else {
                                    if let issue { Text(issue).foregroundStyle(ClaudeTheme.textSecondary) }
                                    if model.canMutate {
                                        Button("Pull Again…") { model.sheet = .action(.pull(reference)) }
                                    }
                                }
                            }
                            if !model.isRemote {
                                Button("Publish Image…") { model.sheet = .action(.publish(image, to: reference)) }
                            }
                        }
                        Section("Containers") {
                            ForEach(model.inventory.containers.filter { $0.reference == reference }) { item in
                                Button { model.inspect(.container(item.id), related: true) } label: {
                                    LabeledContent(item.id, value: !model.isRemote && item.needsRecreation(with: image) ? "Recreate to update" : item.state.capitalized)
                                }
                            }
                            if !model.inventory.containers.contains(where: { $0.reference == reference }) {
                                Text("No containers use this reference.").foregroundStyle(ClaudeTheme.textSecondary)
                            }
                        }
                        if model.canMutate {
                            Button(model.isRemote ? "Remove Image…" : "Remove Local Image…", role: .destructive) { model.sheet = .action(.removeImage(image)) }
                        }
                    }.formStyle(.grouped)
                }
            } else {
                ContentUnavailableView("Image Unavailable", systemImage: "shippingbox")
            }
        }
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
