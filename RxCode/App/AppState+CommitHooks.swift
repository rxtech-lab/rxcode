import Foundation
import RxCodeCore

extension AppState {
    func checkCommitWithAgent(
        _ config: AgentChatHookConfig, project: Project, snapshot: CommitSnapshot, message: String
    ) async throws {
        let instructions = config.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instructions.isEmpty else { throw GitCommitHookError("Enter a prompt for the Agent Chat hook.") }
        let selection: (provider: AgentProvider, model: String)
        if config.model.isEmpty {
            selection = defaultModelSelection(for: project)
        } else if let model = codingModelSections.lazy.flatMap(\.models).first(where: { $0.key == config.model }) {
            selection = (model.provider, model.id)
        } else {
            throw GitCommitHookError("The selected agent model is unavailable. Choose another model in Project Hooks.")
        }
        guard selection.provider != .remote, !localStudioKind(selection.model, provider: selection.provider).isStudio else {
            throw GitCommitHookError("Choose a coding model that can review this checkout in Project Hooks.")
        }

        let prompt = try await snapshot.reviewPrompt(instructions: instructions, message: message)
        let streamID = UUID()
        let checkout = project.path == snapshot.root ? nil : (path: snapshot.root, branch: snapshot.branch)
        try Task.checkCancellation()
        let result = try await withTaskCancellationHandler {
            try await sendCrossProject(
                projectId: project.id, threadId: nil, prompt: prompt, displayText: instructions,
                streamID: streamID, newThreadWorktree: checkout,
                agentProvider: selection.provider, model: selection.model, permissionMode: .default,
                waitForResponse: true, timeoutSeconds: 600, threadLabel: "Before Commit",
                skipHooks: true, includeIDEMCP: false,
                onAccepted: {
                    if Task.isCancelled { self.stopCommitCheck(streamID) }
                }
            )
        } onCancel: {
            Task { @MainActor in self.stopCommitCheck(streamID) }
        }
        try Task.checkCancellation()
        if let error = result.error { throw GitCommitHookError(error) }
        guard result.done else {
            stopCommitCheck(streamID)
            throw GitCommitHookError("The agent did not complete the check in time.")
        }
        try Self.requireCommitApproval(result.assistantText)
    }

    private func stopCommitCheck(_ streamID: UUID) {
        guard let key = sessionStates.first(where: { $0.value.activeStreamId == streamID })?.key else { return }
        recordStreamCompletion(streamId: streamID, sessionId: key, assistantText: "", error: "Commit check cancelled.")
        interruptReviewThread(sessionId: key)
    }

    static func requireCommitApproval(_ reply: String) throws {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let verdicts = lines.filter { $0.hasPrefix("REVIEW_RESULT:") }
        guard verdicts == ["REVIEW_RESULT: PASS"], lines.last == verdicts.last else {
            let reason = lines.last == "REVIEW_RESULT: FAIL" ? "The agent blocked the commit." : "The agent did not return a clear approval."
            throw GitCommitHookError(reason + "\n\n" + text)
        }
    }
}
