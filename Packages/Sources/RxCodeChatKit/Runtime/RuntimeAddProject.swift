#if os(iOS)
import RuntimeProtocol
import RxCodeCore
import SwiftUI

@MainActor public protocol RuntimeFlowcyProjects: AnyObject {
    var projects: [CloudProject] { get }
    func refreshProjects() async throws
}

extension EnvironmentValues {
    @Entry public var runtimeFlowcyProjects: (any RuntimeFlowcyProjects)?
}

/// A Flowcy display name can differ from the GitHub repository and can contain spaces.
struct RuntimeRepository: Identifiable, Equatable {
    let id: String
    let title: String
    let slug: String
    let folder: String
    var address: String { "https://github.com/\(slug).git" }

    init?(_ project: CloudProject) {
        guard let slug = project.repositoryFullName?.trimmingCharacters(in: .whitespacesAndNewlines),
              let match = slug.wholeMatch(of: /([a-zA-Z0-9_.-]+)\/([a-zA-Z0-9_.-]+)/),
              ![".", ".."].contains(String(match.1)), ![".", ".."].contains(String(match.2)) else { return nil }
        id = project.id
        title = project.title
        self.slug = slug
        // Linux workspace names cannot start with a dot.
        folder = match.2.first == "." ? "repo\(match.2)" : String(match.2)
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedStandardContains(query) || slug.localizedStandardContains(query)
    }
}

struct RuntimeProjectDraft {
    enum Source { case flowcy, clone, folder }
    var source: Source
    var selected: RuntimeRepository?
    var flowcyFolder = ""
    var flowcyBranch = ""
    var repository = ""
    var folder = ""
    var branch = ""
    var github = RuntimeGitHubChoice()

    var githubRepository: String? {
        switch source {
        case .flowcy: selected.flatMap { RuntimeGitHub.repository($0.address) }
        case .clone: RuntimeGitHub.repository(RuntimeLink.address(repository))
        case .folder: nil
        }
    }

    mutating func select(_ repo: RuntimeRepository) {
        selected = repo
        flowcyFolder = repo.folder
        flowcyBranch = ""
    }

    func command(id: UUID, credential: RuntimeGitCredential? = nil, flowcyProjectID: String? = nil) -> RuntimeCommand? {
        let name = (source == .flowcy ? flowcyFolder : folder).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if source == .folder { return .link(id: id, folder: name, flowcyProjectID: flowcyProjectID) }
        let url = source == .flowcy ? selected?.address : RuntimeLink.address(repository)
        guard let url, !url.isEmpty else { return nil }
        let ref = (source == .flowcy ? flowcyBranch : branch).trimmingCharacters(in: .whitespacesAndNewlines)
        return .clone(id: id, repository: url, folder: name, branch: ref.isEmpty ? nil : ref,
                      credential: credential, flowcyProjectID: source == .flowcy ? selected?.id : flowcyProjectID)
    }
}

struct RuntimeAddProject: View {
    @Environment(\.runtimeFlowcyProjects) private var cloud
    @Binding var draft: RuntimeProjectDraft
    let project: Project?
    let machineName: String
    var supportsGitHub = false
    @State private var loaded = false
    @State private var query = ""
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            Picker("Source", selection: $draft.source) {
                if project == nil, cloud != nil {
                    Text("Flowcy").tag(RuntimeProjectDraft.Source.flowcy)
                }
                Text("Clone").tag(RuntimeProjectDraft.Source.clone)
                Text("Folder").tag(RuntimeProjectDraft.Source.folder)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.top, 12)

            if draft.source == .flowcy, draft.selected == nil {
                directory
                    .task {
                        if !loaded { await refresh() }
                    }
            } else {
                Form {
                    if draft.source == .flowcy, let repo = draft.selected {
                        Button {
                            draft.selected = nil
                        } label: {
                            HStack {
                                row(repo)
                                Spacer()
                                Text("Change").font(.subheadline)
                            }
                        }
                        fields(folder: $draft.flowcyFolder, branch: $draft.flowcyBranch)
                    } else if draft.source == .clone {
                        TextField("HTTPS or SSH URL", text: $draft.repository)
                            .keyboardType(.URL)
                        fields(folder: $draft.folder, branch: $draft.branch)
                    } else {
                        Section {
                            TextField("Existing folder", text: $draft.folder)
                        } footer: {
                            Text("~/.local/share/rxcode/workspaces/").font(.caption.monospaced())
                        }
                    }
                    if supportsGitHub, draft.githubRepository != nil {
                        RuntimeGitHubFields(choice: $draft.github, machine: machineName)
                    }
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(project?.name ?? "Add Project")
        .navigationSubtitle(machineName)
        .navigationBarTitleDisplayMode(.inline)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .sensoryFeedback(.selection, trigger: draft.source)
        .sensoryFeedback(.selection, trigger: draft.selected)
    }

    @ViewBuilder private func fields(folder: Binding<String>, branch: Binding<String>) -> some View {
        LabeledContent("Folder") {
            TextField("Folder name", text: folder).multilineTextAlignment(.trailing)
        }
        LabeledContent("Branch") {
            TextField("Default", text: branch).multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder private var directory: some View {
        let repositories = cloud?.projects.compactMap(RuntimeRepository.init) ?? []
        if let failure, repositories.isEmpty {
            ContentUnavailableView {
                Label("Couldn’t Load Projects", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure)
            } actions: {
                Button("Retry") { Task { await refresh() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if loaded || !repositories.isEmpty {
            if repositories.isEmpty {
                ContentUnavailableView("No Git Repositories", systemImage: "folder",
                    description: Text("Link a repository in Flowcy or choose Clone."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let matches = repositories.filter { $0.matches(query) }
                List {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search projects", text: $query)
                    }
                    Section {
                        ForEach(matches) { repo in repositoryButton(repo) }
                    }
                }
                .overlay {
                    if matches.isEmpty {
                        ContentUnavailableView.search(text: query)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                    }
                }
                .refreshable { await refresh() }
                .overlay(alignment: .bottom) {
                    if let failure {
                        Text(failure).font(.footnote).padding()
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                            .padding().allowsHitTesting(false)
                    }
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func repositoryButton(_ repo: RuntimeRepository) -> some View {
        Button {
            draft.select(repo)
        } label: {
            HStack {
                row(repo)
                Spacer()
                Image(systemName: "plus.circle")
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("runtime-repo-\(repo.id)")
    }

    private func row(_ repo: RuntimeRepository) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: repo.title).font(.body.weight(.medium)).foregroundStyle(Color.primary)
                if repo.slug != repo.title {
                    Text(verbatim: repo.slug).font(.subheadline).foregroundStyle(Color.secondary)
                }
            }
        } icon: {
            Image(systemName: "folder.fill")
        }
    }

    private func refresh() async {
        guard let cloud else { return }
        failure = nil
        do {
            try await cloud.refreshProjects()
            try Task.checkCancellation()
            loaded = true
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
#endif
