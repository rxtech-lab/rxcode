import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct KubernetesMenuBarRow: View {
    @Environment(KubernetesModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 10) {
            KubernetesContextMenu(compact: true)
            Button {
                openWindow(id: KubernetesWindow.id)
                NSApp.activate()
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Open Kubernetes")
            .help("Open Kubernetes")
        }
        .task { await model.refreshContexts() }
    }
}

struct KubernetesContextMenu: View {
    @Environment(KubernetesModel.self) private var model
    var compact = false

    private var title: String {
        if let name = model.context { return name }
        if model.configError != nil { return "Unavailable" }
        if model.config == nil { return "Loading…" }
        return model.config?.contexts.isEmpty == true ? "No contexts" : "Choose a context"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                if model.switchingTo != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "helm").font(.system(size: compact ? 18 : 22))
                        .foregroundStyle(ClaudeTheme.accent)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(compact
                         ? (model.isRemote ? "Kubernetes · \(model.targetName)" : "Kubernetes")
                         : "Current context")
                        .font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                    Menu {
                        Section("Switch Context") {
                            Picker("Context", selection: Binding(
                                get: { model.context },
                                set: { name in
                                    guard let name else { return }
                                    Task { await model.switchContext(to: name) }
                                }
                            )) {
                                ForEach(model.config?.contexts ?? [], id: \.self) { name in
                                    Text(name).tag(name)
                                }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        }
                        if !compact && !model.isRemote {
                            Button("Add Cluster…", systemImage: "plus") { model.addingCluster = true }
                        }
                        if compact && (!RemoteAgents.machines.isEmpty || model.isRemote) {
                            Menu("Runtime") {
                                Button("This Mac") { model.selectTarget(.local) }
                                ForEach(RemoteAgents.machines) { machine in
                                    Button(machine.name) { model.selectTarget(.remote(machine.id)) }
                                }
                            }
                        }
                        Button("Refresh Contexts", systemImage: "arrow.clockwise") {
                            Task { await model.refreshContexts() }
                        }
                    } label: {
                        Text(model.switchingTo.map { "Switching to \($0)…" } ?? title)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .menuStyle(.borderlessButton)
                    .font(.callout.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(model.busy || model.operation != nil)
                    .accessibilityLabel("Kubernetes context")
                    .accessibilityValue(title)
                    .help(model.configError ?? "Switch the active Kubernetes context (\(title))")
                }
            }
            if let error = model.switchError {
                Text(error).font(.caption).foregroundStyle(ClaudeTheme.statusError).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
