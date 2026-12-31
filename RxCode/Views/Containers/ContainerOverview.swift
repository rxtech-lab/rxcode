import RxCodeCore
import SwiftUI

struct ContainerOverview: View {
    @Environment(ContainersModel.self) private var model
    let item: ManagedContainerInfo

    var body: some View {
        let local = model.inventory.image(for: item.reference)
        let source = model.inventory.images.first { $0.digest == item.digest }
        Form {
            if item.running {
                Section("Live usage") {
                    ContainerUsageCharts(containerID: item.statsKey)
                }
            }
            Section("Container") {
                if model.isRemote { LabeledContent("Runtime", value: model.targetName) }
                LabeledContent("State", value: item.state.capitalized)
                if let started = item.started { LabeledContent(model.isRemote ? "Status" : "Last started", value: started) }
                if let cpus = item.cpus { LabeledContent("CPUs", value: String(cpus)) }
                if let memory = item.memory { LabeledContent("Memory limit", value: containerBytes(memory)) }
                LabeledContent("Image", value: item.imageDisplayName)
                if !item.digest.isEmpty {
                    LabeledContent("Created from", value: item.digest).font(.callout.monospaced()).textSelection(.enabled)
                }
                if let local {
                    Button(model.isRemote ? "View Image" : "View Local Image") { model.inspect(.local(local.reference), related: true) }
                    if !model.isRemote, item.needsRecreation(with: local) {
                        LabeledContent("Current tag", value: local.digest).font(.callout.monospaced()).textSelection(.enabled)
                        Text(item.running ? "Stop this container and recreate it to apply the new image." :
                             "This container still uses the previous image. Recreate it to apply the update.")
                        Button("Recreate…") { model.sheet = .action(.recreate(item, with: local, name: "")) }
                            .disabled(item.state != "stopped")
                    }
                }
            }
            Section("Networking") {
                values("Interfaces", item.networks, empty: "None")
                if !model.isRemote {
                    values("Image-exposed ports", source?.exposedPorts, empty: "None declared")
                }
                values("Host-published ports", item.publishedPorts, empty: "None published")
                if !model.isRemote || item.routes != nil {
                    values("Local domain routes", item.routes, empty: "None reported")
                }
            }.textSelection(.enabled)
            Section("Storage") {
                if item.mounts.isEmpty { Text("No mounts").foregroundStyle(ClaudeTheme.textSecondary) }
                ForEach(item.mounts.indices, id: \.self) { index in
                    let mount = item.mounts[index]
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent(mount.kind, value: mount.readOnly ? "Read only" : "Read and write")
                        Text("\(mount.source) → \(mount.destination)").font(.callout.monospaced()).textSelection(.enabled)
                    }
                }
            }
        }.formStyle(.grouped)
    }

    private func values(_ title: String, _ values: [String]?, empty: String) -> some View {
        LabeledContent(title, value: values.map { $0.isEmpty ? empty : $0.joined(separator: "\n") } ?? "Unavailable")
    }
}
