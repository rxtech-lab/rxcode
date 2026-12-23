import RxCodeCore
import SwiftUI

struct RunRoutingSection: View {
    @Binding var routing: RunRoutingConfiguration
    @State private var showingOptions = false

    var body: some View {
        Section {
            HStack {
                Picker("Routing", selection: $routing.mode) {
                    Text("Automatic").tag(RunRoutingConfiguration.Mode.automatic)
                    Text("Environment Variable").tag(RunRoutingConfiguration.Mode.environment)
                    Text("Custom Command").tag(RunRoutingConfiguration.Mode.custom)
                    Text("Disabled").tag(RunRoutingConfiguration.Mode.disabled)
                }
                .accessibilityIdentifier("run-routing-mode")
                if routing.mode != .disabled {
                    Button("Advanced…") { showingOptions = true }
                        .accessibilityIdentifier("run-routing-advanced")
                }
            }
        } header: {
            Text("Local Services")
        } footer: {
            switch routing.mode {
            case .automatic:
                Text("Choose a free port for supported servers and give each web service a stable local URL.")
            case .environment:
                Text("Pass the selected port to the main command through \(routing.variable). Change the variable in Advanced.")
            case .custom:
                Text("Use $RXCODE_PORT in the command to pass the selected port to your server.")
            case .disabled:
                Text("Use the command’s own port settings and skip service discovery.")
            }
        }
        .sheet(isPresented: $showingOptions) { RunRoutingOptionsSheet(routing: $routing) }
    }
}

struct RunRoutingOptionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding private var routing: RunRoutingConfiguration
    @State private var draft: RunRoutingConfiguration
    @State private var preferredPort: String
    @State private var editing: ServiceDraft?

    init(routing: Binding<RunRoutingConfiguration>) {
        _routing = routing
        _draft = State(initialValue: routing.wrappedValue)
        _preferredPort = State(initialValue: routing.wrappedValue.preferredPort.map(String.init) ?? "")
    }

    private var portValid: Bool { preferredPort.isEmpty || validPort(preferredPort) != nil }
    private var variableValid: Bool { draft.mode != .environment || draft.isValidVariable }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Preferred Port", text: $preferredPort, prompt: Text("Automatic"))
                    if draft.mode == .environment {
                        TextField("Environment Variable", text: $draft.variable, prompt: Text("PORT"))
                    }
                } header: {
                    Text("Server")
                } footer: {
                    if !portValid {
                        Text("Enter a port from 1 to 65535 or leave it empty.").foregroundStyle(ClaudeTheme.statusWarning)
                    } else if !variableValid {
                        Text("Choose a valid variable name such as PORT. RXCODE_EXECUTION_ID is reserved.")
                            .foregroundStyle(ClaudeTheme.statusWarning)
                    } else {
                        Text("RxCode can choose another port if this one is busy. Ports set explicitly in the command take precedence.")
                    }
                }

                Section {
                    Toggle("Rewrite Host to localhost", isOn: $draft.rewriteHost)
                } footer: {
                    Text("Enable this if your server rejects requests to its assigned hostname.")
                }

                Section {
                    ForEach(draft.serviceIDs.keys.sorted(), id: \.self) { port in
                        Button {
                            editing = ServiceDraft(port: port, name: draft.serviceIDs[port] ?? "")
                        } label: {
                            HStack {
                                Text(draft.serviceIDs[port] ?? "")
                                Spacer()
                                Text(String(port)).monospacedDigit().foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Button { editing = ServiceDraft() } label: {
                        Label("Add Service…", systemImage: "plus")
                    }
                } header: {
                    Text("Named Services")
                } footer: {
                    Text("For commands that start several servers, map each listening port to a unique name. Keep that name when changing the port to preserve the bookmark.")
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Advanced Routing")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        draft.preferredPort = validPort(preferredPort)
                        routing = draft
                        dismiss()
                    }
                    .disabled(!portValid || !variableValid)
                }
            }
            .sheet(item: $editing) { item in
                ServiceEditor(services: $draft.serviceIDs, original: item)
            }
        }
        .frame(minWidth: 460, idealWidth: 480, maxWidth: .infinity,
               minHeight: 420, idealHeight: 460, maxHeight: .infinity)
    }
}

private func validPort(_ text: String) -> Int? {
    guard let value = Int(text), (1...65535).contains(value) else { return nil }
    return value
}

private struct ServiceDraft: Identifiable {
    let id = UUID()
    var port: Int?
    var name = ""
}

private struct ServiceEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var services: [Int: String]
    let original: ServiceDraft
    @State private var port: String
    @State private var name: String
    @State private var confirmingRemoval = false

    init(services: Binding<[Int: String]>, original: ServiceDraft) {
        _services = services
        self.original = original
        _port = State(initialValue: original.port.map(String.init) ?? "")
        _name = State(initialValue: original.name)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var error: String? {
        guard !trimmed.isEmpty else { return "Enter a service name." }
        guard let value = validPort(port) else { return "Enter a listening port from 1 to 65535." }
        if value != original.port && services[value] != nil { return "This port already has a service." }
        if services.contains(where: { $0.key != original.port && $0.value.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return "This service name is already in use."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("API"))
                    TextField("Listening Port", text: $port, prompt: Text("8000"))
                } footer: {
                    if let error, !port.isEmpty || !trimmed.isEmpty {
                        Text(error).foregroundStyle(ClaudeTheme.statusWarning)
                    } else if original.port != nil && trimmed != original.name {
                        Text("Changing the name assigns a new URL.")
                    }
                }
                if original.port != nil {
                    Button("Remove Mapping…", role: .destructive) { confirmingRemoval = true }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(original.port == nil ? "Add Service" : "Edit Service")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let value = validPort(port) else { return }
                        if let old = original.port { services.removeValue(forKey: old) }
                        services[value] = trimmed
                        dismiss()
                    }
                    .disabled(error != nil)
                }
            }
            .alert("Remove the mapping for \(original.name)?", isPresented: $confirmingRemoval) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    if let old = original.port { services.removeValue(forKey: old) }
                    dismiss()
                }
            } message: {
                Text("This service may receive a different URL the next time it runs.")
            }
        }
        .frame(minWidth: 380, idealWidth: 420, maxWidth: .infinity,
               minHeight: 220, idealHeight: 260, maxHeight: .infinity)
    }
}
