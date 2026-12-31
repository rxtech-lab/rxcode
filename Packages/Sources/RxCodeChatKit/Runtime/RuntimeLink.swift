import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct RuntimeLink: View {
    @Environment(\.dismiss) private var dismiss
    let machine: ExecutionMachine
    let project: Project?
    var githubEnabled: Bool?
    private var supportsGitHub: Bool {
        githubEnabled ?? (RuntimeDirectory.shared.statuses[machine.id]?.allows(.githubAccess) == true)
    }
    /// Replaced in tests.
    var request: @MainActor (RuntimeCommand, ExecutionMachine) async throws -> RuntimeReply = {
        try await RuntimeDirectory.shared.request($0, on: $1)
    }
    #if os(iOS)
    @State var draft = RuntimeProjectDraft(source: .clone)
    @State private var prepared = false
    @Environment(\.runtimeFlowcyProjects) private var cloud
    private var clone: Bool { draft.source != .folder }
    private var githubRepository: String? { draft.githubRepository }
    private var github: Binding<RuntimeGitHubChoice> { $draft.github }
    #else
    @State private var clone = true
    @State private var repository = ""
    @State private var name = ""
    @State private var branch = ""
    @State private var choice = RuntimeGitHubChoice()
    private var githubRepository: String? { clone ? RuntimeGitHub.repository(Self.address(repository)) : nil }
    private var github: Binding<RuntimeGitHubChoice> { $choice }
    #endif
    private var ready: Bool { !supportsGitHub || githubRepository == nil || github.wrappedValue.ready }
    @State private var busy = false
    @State private var error: String?
    @State private var workspaceID = UUID()
    @State private var access: RuntimeGitAccess?

    var body: some View {
        NavigationStack {
            #if os(iOS)
            RuntimeAddProject(draft: $draft, project: project, machineName: machine.name, supportsGitHub: supportsGitHub)
                .onAppear {
                    guard !prepared else { return }
                    prepared = true
                    if project == nil, cloud != nil { draft.source = .flowcy }
                    draft.folder = project?.name ?? ""
                    if let repo = project?.gitHubRepo {
                        draft.repository = repo.contains("://") ? repo : "https://github.com/" + repo
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { dismiss() }
                    }
                    if draft.source != .flowcy || draft.selected != nil {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(draft.source == .flowcy ? "Add" : clone ? "Clone" : "Link") { submit() }
                                .disabled(!ready || draft.command(id: workspaceID) == nil)
                        }
                    }
                }
                .navigationDestination(item: $access) { signIn($0) }
            #else
            Form {
                Section(machine.name) {
                    Picker("Working copy", selection: $clone) {
                        Text("Clone Repository").tag(true)
                        Text("Link Existing Folder").tag(false)
                    }
                    if clone {
                        TextField("HTTPS or SSH repository URL", text: $repository)
                        TextField("Branch (default if empty)", text: $branch)
                    }
                    TextField("Folder name", text: $name)
                }
                if supportsGitHub, githubRepository != nil {
                    RuntimeGitHubFields(choice: github, machine: machine.name)
                }
                Section {
                    Text("~/.local/share/rxcode/workspaces/\(name)").font(.body.monospaced())
                    Text(
                        "Only committed changes travel through Git. Files on your other devices will stay where they are."
                    )
                    if clone && (!supportsGitHub || githubRepository == nil) {
                        Text("If the repository is private and \(machine.name) can’t open it, you can sign in to Git in the next step.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(project?.name ?? "Remote Project")
            .onAppear {
                // Also runs on the way back from the sign-in page.
                guard name.isEmpty, repository.isEmpty else { return }
                name = project?.name ?? ""
                if let repo = project?.gitHubRepo {
                    repository = repo.contains("://") ? repo : "https://github.com/" + repo
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(clone ? "Clone" : "Link") { submit() }
                        .disabled(busy || !ready || name.isEmpty || (clone && repository.isEmpty))
                }
            }
            .navigationDestination(item: $access) { signIn($0) }
            #endif
        }
        .disabled(busy)
        .onChange(of: githubRepository) { github.wrappedValue = .init() }
        .interactiveDismissDisabled(busy)
        .sensoryFeedback(.impact, trigger: busy) { $1 }
        .overlay {
            if busy {
                ProgressView("Preparing \(machine.name)…").padding().background(.regularMaterial)
            }
        }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .alert(
            "Project unavailable",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .runtimeSize()
    }

    private func signIn(_ access: RuntimeGitAccess) -> some View {
        GitSignIn(access: access, machineName: machine.name, busy: busy) { submit($0) }
    }

    private func command(_ credential: RuntimeGitCredential?) -> RuntimeCommand? {
        let id = project?.id ?? workspaceID
        #if os(iOS)
        return draft.command(id: id, credential: credential, flowcyProjectID: project?.cloudId)
        #else
        return clone
            ? .clone(
                id: id, repository: Self.address(repository), folder: name, branch: branch.isEmpty ? nil : branch,
                credential: credential, flowcyProjectID: project?.cloudId)
            : .link(id: id, folder: name, flowcyProjectID: project?.cloudId)
        #endif
    }

    private func submit(_ credential: RuntimeGitCredential? = nil) {
        guard !busy, ready else { return }
        let repository = supportsGitHub ? githubRepository : nil
        let selection = github.wrappedValue
        busy = true
        Task {
            defer { busy = false }
            do {
                var signIn = credential
                if let repository {
                    signIn = try await selection.credential(for: repository)
                    guard githubRepository == repository, supportsGitHub else { throw CancellationError() }
                }
                guard let command = command(signIn) else { return }
                _ = try await request(command, machine)
                dismiss()
            } catch let failure as GitAccessRequired {
                if repository != nil {
                    if selection.method == .automatic {
                        github.wrappedValue.method = .flowcyApp
                        error = "GitHub requires access to this repository. Choose the Flowcy GitHub App or a personal access token."
                    } else {
                        error = "GitHub refused this sign-in. Check that it has access to this repository."
                    }
                    return
                }
                if access != nil {
                    // Still refused after signing in.
                    error =
                        failure.access.usesSSH
                        ? String(localized: "\(failure.access.host) doesn’t accept the key yet. Check that you added it to an account that can open this repository.", bundle: .module)
                        : String(localized: "\(failure.access.host) refused this sign-in. Check the username, and that the token can read this repository.", bundle: .module)
                }
                access = failure.access
            } catch let failure as RuntimeFailure where clone && failure.message == Self.legacyFailure {
                error = String(localized: "\(machine.name) couldn’t clone this repository. If it is private, update the runtime to sign in to Git from here, or set up Git on the server.", bundle: .module)
            } catch { self.error = error.localizedDescription }
        }
    }

    /// What runtimes that can't ask for a Git sign-in report for every failed clone.
    static let legacyFailure = "Git operation failed. Check repository access on the runtime."

    /// Turns the short SSH form that hosts offer to copy, git@host:owner/repo, into a URL.
    static func address(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /([\w.-]+@[\w.-]+):\/?([^\/].*)/) else { return text }
        return "ssh://\(match.1)/\(match.2)"
    }
}
