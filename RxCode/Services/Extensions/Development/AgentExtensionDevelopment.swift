import AppKit
import Foundation
import RxCodeExtensionBuild

/// Coordinates builds across chat sessions sharing a worktree. Each extension
/// has one installed container, so two reloads must not publish over each other.
actor AgentExtensionDevelopment {
    static let shared = AgentExtensionDevelopment()
    private var changing: Set<String> = []

    func create(workspace: URL, name: String) throws -> String {
        let file = try AgentExtensionBuilder.create(in: workspace, name: name)
        let folder = file.deletingLastPathComponent().path
        return "Created \(file.path) and \(folder)/README.md. Edit the Swift test handler and the README. Optionally add a square PNG at \(folder)/icon.png. Then call ide__reload_extension with name '\(name)'."
    }

    func reload(workspace: URL, name: String, signingIdentity: String?, appState: AppState? = nil,
                requestEnablement: ExtensionEnablementHandler) async throws -> String {
        let identifier = try AgentExtensionBuilder.serviceIdentifier(in: workspace, name: name)
        guard changing.insert(identifier).inserted else { throw DevelopmentError.changeInProgress(name) }
        defer { changing.remove(identifier) }

        let build = try await AgentExtensionBuilder.build(in: workspace, name: name, signingIdentity: signingIdentity)
        try Task.checkCancellation()
        try await AgentExtensionRuntime.shared.reload(
            workspace: workspace,
            bundleIdentifier: build.bundleIdentifier,
            container: build.containerURL,
            generation: build.generation,
            usesManifest: build.usesManifest,
            appState: appState,
            requestEnablement: requestEnablement
        )
        return "Loaded \(name) (build \(build.generation), plugin API \(ExtensionPluginAPI.version)). Call ide__test_extension with name '\(name)' and a text input."
    }

    func uninstall(identifier: String) async throws {
        guard changing.insert(identifier).inserted else { throw DevelopmentError.changeInProgress(identifier) }
        defer { changing.remove(identifier) }
        guard let container = InstalledExtensionMetadata.developmentBuild(identifier) else {
            throw ExtensionBuildError("The development build is missing or has changed. Refresh Extensions and try again.")
        }
        await AgentExtensionRuntime.shared.closeSessions(bundleIdentifier: identifier)
        try Self.unregister(container)
        guard InstalledExtensionMetadata.developmentBuild(identifier) == container else {
            throw ExtensionBuildError("The development build changed during uninstall. Refresh Extensions and try again.")
        }
        // Remove only the generated app. The editable project and its resources stay in place.
        try FileManager.default.removeItem(at: container)
        await AgentExtensionRuntime.shared.forgetDevelopmentBuild(identifier)
    }

    nonisolated static func unregister(_ container: URL) throws {
        let utility = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        do {
            try ExtensionCompiler.run(utility, ["-u", container.path])
        } catch {
            // Disabled or never-approved builds may already be absent from Launch Services.
            guard let id = Bundle(url: container)?.bundleIdentifier else { throw error }
            let apps = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
            if apps.contains(where: { $0.resolvingSymlinksInPath().path == container.resolvingSymlinksInPath().path }) {
                throw error
            }
        }
    }

    func test(workspace: URL, name: String, input: String) async throws -> String {
        let identifier = try AgentExtensionBuilder.serviceIdentifier(in: workspace, name: name)
        guard !changing.contains(identifier) else { throw DevelopmentError.changeInProgress(name) }
        return try await AgentExtensionRuntime.shared.test(workspace: workspace, bundleIdentifier: identifier, input: input)
    }

    private enum DevelopmentError: LocalizedError {
        case changeInProgress(String)

        var errorDescription: String? {
            switch self {
            case .changeInProgress(let name): "Wait for the current change to '\(name)' to finish and try again."
            }
        }
    }
}
