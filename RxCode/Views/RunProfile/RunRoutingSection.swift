import AppKit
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
            if routing.mode != .disabled {
                Toggle("Use HTTPS", isOn: $routing.useHTTPS)
                    .accessibilityIdentifier("run-routing-https")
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
    @State private var caTrusted: Bool?
    @State private var updatingTrust = false
    @State private var trustError: String?
    @State private var confirmingUntrust = false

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
                        Text("Flowcy can choose another port if this one is busy. Ports set explicitly in the command take precedence.")
                    }
                }

                Section {
                    Toggle("Use HTTPS", isOn: $draft.useHTTPS)
                    HStack {
                        Label {
                            Text(caStatusLabel)
                        } icon: {
                            Image(systemName: caTrusted == true ? "checkmark.shield.fill" : "lock.shield")
                                .foregroundStyle(caTrusted == true ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
                        }
                        Spacer()
                        if caTrusted == true {
                            Button("Remove Trust…", role: .destructive) { confirmingUntrust = true }
                                .disabled(updatingTrust)
                        } else {
                            Button("Trust in Keychain…") { trustCA() }
                                .disabled(updatingTrust)
                        }
                        Button("Reveal…") { revealCA() }
                            .help("Reveal Flowcy’s local CA certificate in Finder")
                    }
                    if let trustError {
                        Text(trustError)
                            .font(.caption)
                            .foregroundStyle(ClaudeTheme.statusWarning)
                    }
                } header: {
                    Text("HTTPS")
                } footer: {
                    Text("Flowcy’s built-in browser trusts local HTTPS automatically. Trust the local certificate in macOS Keychain to avoid warnings in Safari, Chrome, and curl.")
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
            .overlay {
                if updatingTrust {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Updating Keychain trust…")
                            .font(.callout)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
            }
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
            .alert("Remove local HTTPS certificate trust?", isPresented: $confirmingUntrust) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) { removeCATrust() }
            } message: {
                Text("External browsers such as Safari and Chrome will show certificate warnings for local HTTPS URLs until you trust the certificate again.")
            }
            .task {
                caTrusted = await RunRouteTLSAuthority.shared.isTrustedInKeychain()
            }
        }
        .frame(minWidth: 460, idealWidth: 500, maxWidth: .infinity,
               minHeight: 480, idealHeight: 540, maxHeight: .infinity)
    }

    private var caStatusLabel: String {
        switch caTrusted {
        case .some(true): "Trusted in macOS Keychain"
        case .some(false): "Built-in browser only"
        case .none: "Checking certificate status…"
        }
    }

    private func trustCA() {
        updatingTrust = true
        trustError = nil
        Task {
            defer { updatingTrust = false }
            do {
                try await RunRouteTLSAuthority.shared.trustInKeychain()
                caTrusted = await RunRouteTLSAuthority.shared.isTrustedInKeychain()
            } catch {
                trustError = error.localizedDescription
            }
        }
    }

    private func removeCATrust() {
        updatingTrust = true
        trustError = nil
        Task {
            defer { updatingTrust = false }
            do {
                try await RunRouteTLSAuthority.shared.removeTrustFromKeychain()
                caTrusted = await RunRouteTLSAuthority.shared.isTrustedInKeychain()
            } catch {
                trustError = error.localizedDescription
            }
        }
    }

    private func revealCA() {
        Task {
            do {
                let url = try await RunRouteTLSAuthority.shared.ensureCACertificateFile()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                trustError = error.localizedDescription
            }
        }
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
