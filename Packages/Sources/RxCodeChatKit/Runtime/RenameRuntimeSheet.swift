import SwiftUI

struct RenameRuntimeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var name: String
    @State private var error: String?
    let machine: ExecutionMachine
    let save: (String) throws -> Void

    init(machine: ExecutionMachine, save: @escaping (String) throws -> Void) {
        self.machine = machine
        self.save = save
        _name = State(initialValue: machine.name)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !trimmed.isEmpty && trimmed != machine.name }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Runtime name", text: $name)
                        .focused($focused)
                        .autocorrectionDisabled()
                        .onSubmit(submit)
                    LabeledContent("Hostname", value: machine.hostName)
                    Button("Use Default Name") { name = machine.hostName }
                        .disabled(trimmed == machine.hostName)
                } footer: {
                    Text("This name appears only on this device.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Rename Runtime")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: submit).disabled(!canSave)
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 420, idealWidth: 460, minHeight: 230, idealHeight: 250, maxHeight: .infinity)
        #else
            .presentationDetents([.medium, .large])
        #endif
        .onAppear { focused = true }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .alert("Couldn’t rename runtime", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func submit() {
        guard canSave else { return }
        do {
            try save(trimmed)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
