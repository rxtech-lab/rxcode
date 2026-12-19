import Foundation
import RxCodeCore

extension AppState {
    /// Only user-added projects have a folder the chat can reassign.
    func chatProject(in window: WindowState) -> Project? {
        guard let selected = window.selectedProject, !selected.isGlobalChat else { return nil }
        return projects.contains { $0.id == selected.id } ? selected : nil
    }

    @concurrent private static func folderAvailable(_ path: String) async -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            && directory.boolValue && FileManager.default.isReadableFile(atPath: path)
    }

    @discardableResult
    func checkProjectFolder(in window: WindowState) async -> Bool {
        guard let project = chatProject(in: window) else { return true }
        let session = window.currentSessionId
        let available = await Self.folderAvailable(project.path)
        guard !Task.isCancelled, window.currentSessionId == session,
              window.selectedProject?.id == project.id,
              window.selectedProject?.path == project.path else { return false }
        let unavailablePath = available ? nil : project.path
        if window.unavailableProjectPath != unavailablePath { window.unavailableProjectPath = unavailablePath }
        return available
    }

    func observeProjectFolder(in window: WindowState) async {
        guard let project = chatProject(in: window) else { return }
        let watcher = DirectoryWatcher()
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        await watcher.watch(url: URL(fileURLWithPath: project.path, isDirectory: true)) {
            continuation.yield(())
        }
        continuation.yield(())
        for await _ in events {
            guard await checkProjectFolder(in: window) else { break }
        }
        await watcher.unwatchAll()
    }

    func changeProjectFolder(_ project: Project, to url: URL, in window: WindowState) async throws {
        let path = url.standardizedFileURL.path
        guard url.isFileURL, await Self.folderAvailable(path) else {
            throw FolderError("Choose an existing folder that RxCode can read.")
        }
        let others = projects.filter { $0.id != project.id }
        let repo = try await Task.detached(priority: .userInitiated) {
            let destination = url.resolvingSymlinksInPath().standardizedFileURL.path
            if let other = others.first(where: {
                URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path == destination
            }) {
                throw FolderError("This folder already belongs to “\(other.name)”. Choose a different folder.")
            }
            return FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
                ? detectGitHubOwnerRepo(at: path) : nil
        }.value
        guard let index = projects.firstIndex(where: { $0.id == project.id && $0.path == project.path }),
              !projects.contains(where: { $0.id != project.id && $0.path == path }) else {
            throw FolderError("The project list changed. Choose the folder again.")
        }

        // Keep the project ID, thread selection and drafts in every open window.
        let original = projects[index]
        projects[index].path = path
        projects[index].gitHubRepo = repo
        do {
            try await persistence.saveProjects(projects)
        } catch {
            if let current = projects.firstIndex(where: { $0.id == project.id && $0.path == path }) {
                projects[current].path = original.path
                projects[current].gitHubRepo = original.gitHubRepo
            }
            throw error
        }
        guard let updated = projects.first(where: { $0.id == project.id && $0.path == path }) else { return }
        let windows = registeredWindows().filter { $0 !== window } + [window]
        for target in windows where target.selectedProject?.id == updated.id {
            target.selectedProject = updated
            target.unavailableProjectPath = nil
        }
        if activeProjectPath == original.path {
            activeProjectPath = path
            await refreshMCPServers()
        }
    }
}

private nonisolated struct FolderError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}
