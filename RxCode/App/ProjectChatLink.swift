import Foundation
import RxCodeCore

/// External links may propose a draft, never a working directory or a send action.
struct ProjectChatLink: Sendable {
    let repository: String
    let prompt: String

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "rxcode", parts.host == "chat", parts.path.isEmpty,
              parts.user == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 2,
              let git = items.first(where: { $0.name == "git" })?.value,
              let repository = parseGitHubOwnerRepo(from: git),
              let prompt = items.first(where: { $0.name == "prompt" })?.value,
              prompt.utf8.count <= 32768, !prompt.contains("\0"),
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.repository = repository
        self.prompt = prompt
    }

    func match(in projects: [Project]) async -> Project? {
        // Check likely matches first, but verify origin even when the cached
        // GitHub association is stale or missing. Never run Git on a URL path.
        let candidates = projects.filter { !$0.isGlobalChat }
        let likely = candidates.filter { $0.gitHubRepo?.lowercased() == repository.lowercased() }
        let others = candidates.filter { $0.gitHubRepo?.lowercased() != repository.lowercased() }
        for project in likely + others {
            guard !Task.isCancelled else { return nil }
            if let origin = await GitHelper.run(["remote", "get-url", "origin"], at: project.path, timeout: 3),
               parseGitHubOwnerRepo(from: origin)?.lowercased() == repository.lowercased() {
                return project
            }
        }
        return nil
    }
}

struct ProjectChatDraft: Equatable {
    let projectID: UUID
    let prompt: String
}

extension WorkspaceManager {
    func chatDestination(for link: ProjectChatLink, preferredID: String) async -> (workspaceID: String, draft: ProjectChatDraft)? {
        let ordered = [preferredID] + workspaces.map(\.id).filter { $0 != preferredID }
        for id in ordered {
            let projects: [Project]
            if let state = loadedAppStates.first(where: { $0.activeWorkspace.id == id && $0.isInitialized }) {
                projects = state.projects.filter { !state.isAgentProject($0.id) }
            } else {
                // Inspect unopened workspaces without starting their background services.
                let file = AppSupport.workspaceScopedURL(id: id).appendingPathComponent("projects.json")
                projects = await Task.detached {
                    try? JSONDecoder().decode([Project].self, from: Data(contentsOf: file))
                }.value ?? []
            }
            guard let match = await link.match(in: projects) else { continue }
            return (id, ProjectChatDraft(projectID: match.id, prompt: link.prompt))
        }
        return nil
    }
}

extension AppState {
    // Startup restores the task board before external navigation can take over.
    func consumeProjectChatDraft(in window: WindowState) {
        guard window.isInitialized, let draft = desktopChatDraft else { return }
        desktopChatDraft = nil
        presentChatDraft(draft.prompt, projectID: draft.projectID, in: window)
    }

    func presentChatDraft(_ prompt: String, projectID: UUID, in window: WindowState) {
        guard let project = projects.first(where: { $0.id == projectID }),
              !project.isGlobalChat, !isAgentProject(projectID) else {
            window.errorMessage = "The requested project is unavailable for a new chat."
            window.showError = true
            return
        }
        guard window.attachments.isEmpty else {
            window.errorMessage = "Send or remove your attachments before opening a chat link."
            window.showError = true
            return
        }
        if window.selectedProject?.id == projectID, window.currentSessionId == nil, !window.inputText.isEmpty {
            // Reveal the draft without resetting its worktree or model selection.
            window.cancelSessionSwitchTask()
            window.showsWorkspaceConversation = false
            window.generalRoute = chatRoute(for: project)
            window.requestInputFocus = true
        } else {
            startNewChat(inProject: projectID, window: window)
        }
        guard window.inputText.isEmpty || window.inputText == prompt else {
            window.errorMessage = "This project already has an unsent draft. Send or clear it, then open the link again."
            window.showError = true
            return
        }
        window.inputText = prompt
    }
}
