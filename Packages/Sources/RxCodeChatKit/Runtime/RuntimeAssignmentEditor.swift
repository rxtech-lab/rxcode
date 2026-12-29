import RuntimeProtocol
import SwiftUI

struct RuntimeAssignmentEditor: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let owner: RuntimeAgent
    let helpers: [RuntimeAgent]
    let folders: [RuntimeWorkspace]
    let request: RuntimeAgentRequest
    let assigned: (RuntimeRun) -> Void
    @State private var selected: UUID?
    @State private var workspace: UUID?
    @State private var prompt = ""
    @State private var pending: RuntimeSubmission?
    @State private var busy = false
    @State private var error: String?

    private var helper: RuntimeAgent? { helpers.first { $0.id == selected } }
    private var instructions: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Assigning agent", value: owner.name)
                    LabeledContent("Run on", value: machine.name)
                    Picker("Subagent", selection: $selected) {
                        Text("Choose Agent").tag(nil as UUID?)
                        ForEach(helpers) { agent in
                            Text("\(agent.name) · \(agent.provider.name)").tag(Optional(agent.id))
                        }
                    }
                    .sensoryFeedback(.selection, trigger: selected)
                    Picker("Workspace", selection: $workspace) {
                        Text("Subagent folder").tag(nil as UUID?)
                        ForEach(folders) { folder in
                            Text(URL(filePath: folder.path).lastPathComponent).tag(Optional(folder.id))
                        }
                    }
                    .sensoryFeedback(.selection, trigger: workspace)
                } footer: {
                    Text("The subagent uses its own model and memory. Only the task instructions are shared.")
                }
                Section("Instructions") {
                    TextField("What should the subagent do?", text: $prompt, axis: .vertical)
                        .lineLimit(4...10)
                }
            }
            .formStyle(.grouped)
            .disabled(pending != nil)
            .navigationTitle("Assign Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(pending == nil ? "Assign" : "Retry") { submit() }
                        .disabled(helper == nil || instructions.isEmpty)
                }
            }
        }
        .runtimeOperation(busy: busy, error: $error)
        .runtimeSize()
    }

    private func submit() {
        guard !busy, let helper, owner.id != helper.id, !instructions.isEmpty else { return }
        // Retrying a lost acknowledgement must never start a second assignment.
        let message = pending ?? RuntimeSubmission(workspace: workspace, agent: helper.id,
            provider: helper.provider, model: helper.model, prompt: instructions, delegatedBy: owner.id)
        pending = message
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let result = try await request(.submit(message)).runs?.first, result.submission == message else {
                    error = "Assignment was not confirmed. Retry to check the same task."
                    return
                }
                assigned(result)
                dismiss()
            } catch {
                if error is RuntimeFailure { pending = nil }
                self.error = error.localizedDescription
            }
        }
    }
}
