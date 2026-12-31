import RuntimeProtocol
import SwiftUI

extension RemoteAgents {
    /// The app keeps its Flowcy account bearer. Only project credentials cross the pairing.
    public static var authorizeGitHub: (@MainActor (String) async throws -> RuntimeGitCredential)?
}

struct RuntimeGitHubChoice {
    var method: RuntimeGitHubMethod = .automatic
    var token = ""
    private var trimmed: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }
    var ready: Bool { method != .personalToken || !trimmed.isEmpty }

    @MainActor func credential(for repository: String) async throws -> RuntimeGitCredential? {
        switch method {
        case .automatic: return nil
        case .personalToken:
            guard ready else { throw RuntimeFailure("Enter your GitHub personal access token.") }
            return .init(username: "x-access-token", password: trimmed)
        case .flowcyApp:
            guard let authorize = RemoteAgents.authorizeGitHub else {
                throw RuntimeFailure("Sign in to Flowcy to use the GitHub App.")
            }
            return try await authorize(repository)
        }
    }
}

struct RuntimeGitHubFields: View {
    @Binding var choice: RuntimeGitHubChoice
    let machine: String
    var editing = false

    var body: some View {
        Section {
            Picker("Sign in with", selection: $choice.method) {
                if !editing { Text("Runtime Default").tag(RuntimeGitHubMethod.automatic) }
                Text("Flowcy GitHub App").tag(RuntimeGitHubMethod.flowcyApp)
                Text("Personal Access Token").tag(RuntimeGitHubMethod.personalToken)
            }
            #if os(macOS)
            .pickerStyle(.radioGroup)
            #else
            .pickerStyle(.inline)
            .labelsHidden()
            #endif
            .accessibilityIdentifier("runtime-github-method")
            .sensoryFeedback(.selection, trigger: choice.method)
            .onChange(of: choice.method) { choice.token = "" }
            if choice.method == .personalToken {
                SecureField("Personal access token", text: $choice.token)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("runtime-github-token")
                if let url = GitSignIn.tokenPage(for: "github.com") {
                    Link("Create a Token…", destination: url)
                }
            }
        } header: {
            Text(editing ? "Sign-In Method" : "GitHub Access")
        } footer: {
            switch choice.method {
            case .automatic:
                Text("Use the runtime’s Git settings. Choose a sign-in to let agents push branches and open pull requests.")
            case .flowcyApp:
                Text("Agents on \(machine) can push and open pull requests as the app for this repository. Reconnect after 30 days.")
            case .personalToken:
                Text("Grant write access to Contents and Pull requests. The token is stored on \(machine) and available to agents working on this project.")
            }
        }
    }
}

public struct RuntimeGitHubAccessSheet: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: RuntimeWorkspace
    let machine: String
    let request: @MainActor (RuntimeCommand) async throws -> RuntimeReply
    @State private var choice: RuntimeGitHubChoice
    @State private var busy = false
    @State private var error: String?
    @State private var removing = false

    public init(workspace: RuntimeWorkspace, machine: String,
                request: @escaping @MainActor (RuntimeCommand) async throws -> RuntimeReply) {
        self.workspace = workspace
        self.machine = machine
        self.request = request
        _choice = State(initialValue: .init(method: workspace.githubMethod == .personalToken ? .personalToken : .flowcyApp))
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Repository", value: workspace.githubRepository ?? "")
                    LabeledContent("Runtime", value: machine)
                    LabeledContent("Current access") {
                        switch workspace.githubMethod ?? .automatic {
                        case .automatic: Text("Runtime Default")
                        case .flowcyApp: Text("Flowcy GitHub App")
                        case .personalToken: Text("Personal Access Token")
                        }
                    }
                }
                RuntimeGitHubFields(choice: $choice, machine: machine, editing: true)
                if (workspace.githubMethod ?? .automatic) != .automatic {
                    Section {
                        Button("Remove Sign-In", role: .destructive) { removing = true }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("GitHub Access")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(workspace.githubMethod == .flowcyApp && choice.method == .flowcyApp ? "Reconnect" : "Save") {
                        update()
                    }.disabled(!choice.ready || workspace.githubRepository == nil)
                }
            }
            .confirmationDialog("Remove this project’s GitHub sign-in?", isPresented: $removing, titleVisibility: .visible) {
                Button("Remove Sign-In", role: .destructive) { update(remove: true) }
            } message: {
                Text("Future jobs will use the runtime’s Git settings. This won’t revoke the token or uninstall the app on GitHub.")
            }
        }
        .runtimeSize()
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .overlay {
            if busy { ProgressView("Updating access…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) }
        }
        .sensoryFeedback(.impact, trigger: busy) { $1 }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .alert("Couldn’t Update GitHub Access", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func update(remove: Bool = false) {
        guard let repository = workspace.githubRepository, !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let credential = remove ? nil : try await choice.credential(for: repository)
                _ = try await request(.setGitHubAccess(workspace.id, repository: repository, credential: credential))
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
