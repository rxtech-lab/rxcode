import RxCodeCore
import SwiftUI

extension KubeAction {
    var progressTitle: String {
        switch self {
        case .scale: "Scaling workload…"
        case .restart: "Requesting rollout restart…"
        case .delete: "Requesting deletion…"
        }
    }

    var successTitle: String {
        switch self {
        case .scale(let count): "Replica count set to \(count)"
        case .restart: "Rollout restart requested"
        case .delete: "Deletion requested"
        }
    }

    fileprivate func title(for kind: KubeKind) -> String {
        switch self {
        case .scale: "Scale Workload"
        case .restart: "Restart Workload"
        case .delete: kind == .deployments ? "Delete Deployment" : "Delete Pod"
        }
    }
}

struct KubernetesActions: View {
    @Environment(KubernetesModel.self) private var model
    let item: KubeResource

    var body: some View {
        if model.canMutate, item.status != "Terminating" {
            if let replicas = item.replicas {
                Button("Scale…", systemImage: "arrow.up.and.down") { model.prepare(.scale(replicas), for: item) }
            }
            if item.kind == .deployments {
                Button("Delete Deployment…", systemImage: "trash", role: .destructive) { model.prepare(.delete, for: item) }
            }
            switch item.kind {
            case .deployments, .statefulsets, .daemonsets:
                Button("Restart…", systemImage: "arrow.clockwise") { model.prepare(.restart, for: item) }
            case .pods:
                Button("Delete Pod…", systemImage: "trash", role: .destructive) { model.prepare(.delete, for: item) }
            default:
                EmptyView()
            }
        }
    }
}

struct KubernetesActionSheet: View {
    @Environment(KubernetesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let operation: KubernetesModel.Operation
    @State private var replicas: String
    @State private var confirming = false

    init(operation: KubernetesModel.Operation) {
        self.operation = operation
        _replicas = State(initialValue: String(operation.resource.replicas ?? 0))
    }

    private var count: Int? {
        guard let value = Int32(replicas), value >= 0 else { return nil }
        return Int(value)
    }

    private var action: KubeAction? {
        guard case .scale = operation.action else { return operation.action }
        guard let count, count != operation.resource.replicas else { return nil }
        return .scale(count)
    }

    private var destructive: Bool { action == .delete || action == .scale(0) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Target") {
                    LabeledContent("Context", value: operation.context)
                    LabeledContent("Namespace", value: operation.resource.namespace ?? "—")
                    LabeledContent("Name", value: operation.resource.name)
                }
                .textSelection(.enabled)
                switch operation.action {
                case .scale(let current):
                    Section {
                        LabeledContent("Current", value: String(current))
                        LabeledContent("Desired") {
                            TextField("Desired replicas", text: $replicas)
                                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 110)
                            Stepper("Adjust replicas", value: Binding(
                                get: { count ?? current }, set: { replicas = String($0) }
                            ), in: 0...Int(Int32.max)).labelsHidden()
                        }
                    } header: {
                        Text("Replicas")
                    } footer: {
                        if count == nil {
                            Text("Enter a whole number from 0 through 2,147,483,647.").foregroundStyle(ClaudeTheme.statusError)
                        } else if count == 0 {
                            Text("Scaling to zero stops all pods in this workload.").foregroundStyle(ClaudeTheme.statusWarning)
                        } else {
                            Text("Kubernetes will create or remove pods to reach the desired count.")
                        }
                    }
                case .restart:
                    Text("Request a new rollout. Kubernetes will replace pods according to the workload’s update strategy.")
                case .delete:
                    if operation.resource.kind == .deployments {
                        Text("Deleting this deployment also removes its managed replica sets and pods. Traffic to this workload may stop.")
                    } else {
                        Text("Deleting this pod stops its containers and discards ephemeral data. A controller may create a replacement.")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(ClaudeTheme.background)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(operation.action.title(for: operation.resource.kind))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(operation.action.title(for: operation.resource.kind), role: destructive ? .destructive : nil) {
                        if destructive { confirming = true }
                        else { submit() }
                    }
                    .disabled(action == nil || model.busy)
                }
            }
            .confirmationDialog(action == .delete ? "Delete \(operation.resource.name)?" : "Scale to zero?",
                                isPresented: $confirming, titleVisibility: .visible) {
                Button(action == .delete ? operation.action.title(for: operation.resource.kind) : "Scale to Zero", role: .destructive) { submit() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(operation.context) · \(operation.resource.namespace ?? "—") · \(operation.resource.name)")
            }
        }
        .frame(width: 500, height: 390)
        .appThemeForeground()
    }

    private func submit() {
        guard let action else { return }
        Task { await model.perform(operation, action: action) }
    }
}
