import Foundation
import RxCodeCore
import RxCodeSync

extension AppState {
    func performMobileChatModel(_ request: MobileChatModelRequest, apply: Bool) async throws -> Data {
        let id = resolveCurrentSessionId(request.sessionID)
        let choice = request.selection
        guard let index = allSessionSummaries.firstIndex(where: { $0.id == id }),
              let project = sessionProject(id: allSessionSummaries[index].projectId),
              !isAgentProject(project.id) else {
            throw MobileRemoteConfigError.invalidRequest("This chat cannot change models.")
        }
        let summary = allSessionSummaries[index]
        let current = stateForSession(id)
        let window = WindowState()
        window.selectedProject = project
        window.currentSessionId = id
        window.sessionAgentProvider = current.agentProvider ?? summary.agentProvider
        window.sessionModel = current.model ?? summary.model
        guard availableAgentModelSections(includeFlowcy: true).contains(where: { section in
            section.models.contains { $0.provider == choice.provider && $0.id == choice.model }
        }), canSelectModel(choice.model, provider: choice.provider, in: window) else {
            throw MobileRemoteConfigError.invalidRequest("This model is unavailable for this chat on your Mac.")
        }

        if !apply {
            await loadReasoningLevels(for: choice.provider, model: choice.model, cwd: summary.worktreePath ?? project.path)
            return try JSONEncoder().encode(reasoningLevels(for: choice.provider, model: choice.model))
        }
        guard !current.isStreaming, !current.queueDispatchInProgress else {
            throw MobileRemoteConfigError.invalidRequest("Wait for the current turn to finish before changing models.")
        }
        if let effort = choice.effort,
           !reasoningLevels(for: choice.provider, model: choice.model).contains(where: { $0.id == effort }) {
            throw MobileRemoteConfigError.invalidRequest("Choose a supported thinking level for this model.")
        }

        // Update this chat only. Leave the Mac's project defaults and other chats alone.
        let clientID = choice.provider == .acp ? acpSelectionParts(for: choice.model)?.clientId : nil
        updateState(id) {
            $0.selectModel(choice.model, provider: choice.provider, clientID: clientID)
            $0.setEffort(choice.effort)
        }
        for open in registeredWindows() where open.currentSessionId == id {
            open.sessionAgentProvider = choice.provider
            open.sessionModel = choice.model
            open.sessionEffort = choice.effort
        }
        var updated = summary
        updated.agentProvider = choice.provider
        updated.model = choice.model
        updated.effort = choice.effort
        allSessionSummaries[index] = updated
        if let row = threadStore.fetch(id: id) {
            row.agentProviderRaw = choice.provider.rawValue
            row.model = choice.model
            row.effort = choice.effort
            threadStore.save()
        }
        broadcastMobileSessionStatus(sessionID: id)
        return try JSONEncoder().encode(mobileSessionSummary(from: updated))
    }
}
