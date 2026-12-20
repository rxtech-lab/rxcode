import Foundation
import RxCodeCore

extension AppState {
    /// Capture the provider's working directory and stable thread ID. The
    /// foreground window may be showing another checkout when the scan ends.
    @discardableResult
    func scheduleTurnLint(
        sessionKey: String, streamID: UUID, root: String, hasQueue: Bool, repairing: Bool,
        enabled: @escaping @Sendable (String) async -> Bool = { path in
            (try? await FlowcyLintRunner.shared.policy(root: path).afterTurn) == true
        },
        scan: @escaping @Sendable (String) async throws -> LintReport = { path in
            try await FlowcyLintRunner.shared.scan(root: path, changed: true)
        }
    ) -> Task<Void, Never>? {
        guard !hasQueue, !repairing, sessionStates[sessionKey]?.lintTurnID != streamID,
              canLint(sessionKey, streamID), !hookController.threadSkipsHooks(sessionId: sessionKey),
              !sessionEndHooksSuppressed(sessionKey: sessionKey, sessionId: sessionKey) else { return nil }

        sessionStates[sessionKey]?.lintTurnID = streamID
        return Task { [weak self] in
            guard await enabled(root), let self, canLint(sessionKey, streamID) else { return }
            let message: String
            let failed: Bool
            do {
                let report = try await scan(root)
                failed = report.exitCode != 0
                message = report.turnSummary
            } catch is CancellationError {
                return
            } catch {
                failed = true
                message = "Lint incomplete. \(error.localizedDescription)"
            }
            guard !Task.isCancelled, canLint(sessionKey, streamID),
                  sessionStates[sessionKey]?.lintTurnID == streamID else { return }
            let card = hookController.insertCard(
                sessionKey: sessionKey, toolName: Self.hookToolName(for: "Lint"),
                input: ["name": .string("Lint"), "trigger": .string("After successful turn"), "cwd": .string(root)]
            )
            hookController.completeCard(card, sessionKey: sessionKey, result: message, isError: failed)
        }
    }

    private func canLint(_ key: String, _ id: UUID) -> Bool {
        guard let state = sessionStates[key], state.lastTurnID == id, state.todoContinuationSource == id,
              !state.isStreaming, state.activeStreamId == nil, state.liveBackgroundTaskIds.isEmpty,
              state.pendingSteers.isEmpty, !state.queueDispatchInProgress, !state.queueFlushDeferred else { return false }
        return threadStore.loadQueue(sessionKey: key).isEmpty
    }
}

private extension LintReport {
    var turnSummary: String {
        let unresolved = coverage.filter { $0.status == "unresolved" }
        let verified = coverage.filter { $0.status == "verified" }.count
        let summary = exitCode == 2 ? "Lint incomplete" : (exitCode == 1 ? "Lint failed" : "Lint passed")
        var lines = ["\(summary) · \(findings.count) findings · \(verified) verified · \(unresolved.count) unresolved"]
        if let failure { lines.append(failure) }
        for finding in findings {
            let location = "\(finding.path):\(finding.range.start.line + 1):\(finding.range.start.character + 1)"
            lines.append("\(location) [\(finding.severity)] \(finding.rule) · \(finding.message)")
            if let route = finding.route { lines.append(route.joined(separator: " → ")) }
        }
        for issue in unresolved { lines.append("\(issue.path) [\(issue.rule)] \(issue.message)") }
        return lines.joined(separator: "\n")
    }
}
