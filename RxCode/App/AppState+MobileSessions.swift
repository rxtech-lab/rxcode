import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    struct MobilePendingWorktree {
        let path: String
        let branch: String
    }

    func handleMobileNewSessionRequest(_ request: NewSessionRequestPayload, fromHex: String) async {
        do {
            let sessionID = try await startMobileSession(request)
            await sendMobileSnapshot(toHex: fromHex, activeSessionID: sessionID)
        } catch {
            logger.error("[MobileSync] new thread failed project=\(request.projectID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            await sendMobileSnapshot(toHex: fromHex, activeSessionID: nil)
        }
    }

    func startMobileSession(_ request: NewSessionRequestPayload, attachments: [Attachment] = []) async throws -> String {
        guard let project = projects.first(where: { $0.id == request.projectID }) else {
            throw AgentHubError.sendFailed(String(localized: "The project is no longer available on your Mac."))
        }

        let initialText = request.initialText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !initialText.isEmpty || !attachments.isEmpty else {
            return createMobilePlaceholderSession(project: project, requestID: request.clientRequestID)
        }

        let window = WindowState()
        window.selectedProject = project
        // Per-thread agent config captured in the mobile new-thread sheet. These
        // session-scoped fields win over the project/global defaults in
        // `effectiveModelSelection`, so the thread runs on exactly the chosen
        // model — and starts in plan mode when requested. Carrying the config in
        // the request also removes the `settings_update`/`newSessionRequest`
        // ordering race.
        if let provider = request.selectedAgentProvider {
            window.sessionAgentProvider = provider
        }
        if let model = request.selectedModel, !model.isEmpty {
            window.sessionModel = model
        }
        if let effort = request.selectedEffort, !effort.isEmpty, effort != "auto" {
            window.sessionEffort = effort
        }
        if let mode = request.permissionMode {
            window.sessionPermissionMode = mode
        }
        window.sessionPlanMode = request.planMode ?? false
        if let pending = mobilePendingWorktrees.removeValue(forKey: project.id) {
            window.pendingWorktreePath = pending.path
            window.pendingWorktreeBranch = pending.branch
        }
        let prompt = buildPromptWithAttachments(initialText, attachments: attachments)
        guard await sendPrompt(prompt, displayText: initialText, attachments: attachments,
                               messageID: request.clientRequestID, in: window) != nil,
              let sessionID = window.currentSessionId else {
            throw AgentHubError.sendFailed(String(localized: "Your Mac couldn't start the thread."))
        }
        return resolveCurrentSessionId(sessionID)
    }

    /// Apply a mobile-initiated lifecycle action (rename / archive / unarchive /
    /// delete) to an existing thread, then push a fresh snapshot back so the
    /// requesting device reconciles immediately. The action mutators each
    /// schedule their own broadcast for the remaining paired devices.
    func handleMobileThreadActionRequest(_ request: ThreadActionRequestPayload, fromHex: String) async {
        // The mobile may hold a session id the CLI has since advanced
        // (pending-→real swap, or a compaction boundary). Follow the redirect
        // chain so the action lands on the live thread.
        let sessionID = resolveCurrentSessionId(request.sessionID)
        guard let summary = allSessionSummaries.first(where: { $0.id == sessionID }) else {
            logger.error("[MobileSync] thread action=\(request.action.rawValue, privacy: .public) for unknown thread=\(request.sessionID, privacy: .public)")
            await sendMobileSnapshot(toHex: fromHex, activeSessionID: nil)
            return
        }

        logger.info("[MobileSync] applying thread action=\(request.action.rawValue, privacy: .public) thread=\(sessionID, privacy: .public)")

        let session = summary.makeSession()
        // Mobile actions aren't tied to a desktop window; a fresh WindowState
        // keeps the data-layer mutators happy without disturbing open windows.
        let window = WindowState()

        switch request.action {
        case .rename:
            let title = request.newTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { break }
            await renameSession(session, to: title)
        case .archive:
            await archiveSession(session, in: window)
        case .unarchive:
            await unarchiveSession(session, in: window)
        case .delete:
            await deleteSession(session, in: window)
        }

        await sendMobileSnapshot(toHex: fromHex, activeSessionID: nil)
    }
}
