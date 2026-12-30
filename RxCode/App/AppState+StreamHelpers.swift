import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync

extension AppState {
    func finalizeAgentStream(agentProvider: AgentProvider, streamId: UUID) async {
        let turnBackend = backend(for: agentProvider, streamID: streamId)
        let streamId = backendStreamID(streamId)
        await turnBackend.finalize(streamId: streamId)
    }

    /// Release the per-session IDE-MCP listener allocated for ACP turns.
    /// Safe to call for non-ACP providers (no-op).
    func releaseIDESession(sessionKey: String) async {
        managedMCPBindings[sessionKey] = nil
        await ideMCPServer.release(sessionKey: sessionKey)
    }

    func consumeAgentStderr(agentProvider: AgentProvider, streamId: UUID) async -> String? {
        await backend(for: agentProvider, streamID: streamId).consumeStderr(for: backendStreamID(streamId))
    }

    static func formatModelId(_ raw: String) -> String {
        let lower = raw.lowercased()
        let family: String
        if lower.contains("opus") { family = "Opus" }
        else if lower.contains("sonnet") { family = "Sonnet" }
        else if lower.contains("haiku") { family = "Haiku" }
        else { return raw }

        let parts = lower.components(separatedBy: CharacterSet(charactersIn: "-"))
        if let idx = parts.firstIndex(where: { $0 == family.lowercased() }),
           idx + 1 < parts.count
        {
            let ver = parts[(idx + 1)...].prefix(2).filter { $0.allSatisfy(\.isNumber) }
            if !ver.isEmpty { return "\(family) \(ver.joined(separator: "."))" }
        }
        return family
    }

    func applyACPModeState(_ modeEvent: ACPModeStateEvent, sessionKey: String) {
        updateState(sessionKey) { state in
            state.acpAvailablePermissionModes = modeEvent.availableModes.isEmpty ? nil : modeEvent.availableModes
            state.acpConfirmedPermissionMode = modeEvent.confirmedMode
            state.acpHasNativeAutoMode = modeEvent.hasNativeAuto
            state.acpNativeAutoName = modeEvent.nativeAutoName
            state.acpIsAntigravity = modeEvent.isAntigravity
            state.acpModeSwitchError = modeEvent.modeSwitchFailed ? modeEvent.failureMessage : nil
            state.acpHoldNextPromptForManualConfirmation = modeEvent.holdNextPromptForManualConfirmation
            if modeEvent.modeSwitchFailed, let confirmed = modeEvent.confirmedMode {
                state.permissionMode = confirmed
            }
        }
        if modeEvent.modeSwitchFailed, let confirmed = modeEvent.confirmedMode {
            for target in registeredWindows()
            where target.currentSessionId.map(resolveCurrentSessionId) == sessionKey {
                target.sessionPermissionMode = confirmed
            }
        }
    }

    // MARK: - Editing File Snapshot Capture

    /// Claude supplies a single file_path. A Codex patch can touch multiple paths.
    nonisolated static func editingFilePaths(toolName: String, input: [String: JSONValue]) -> [String] {
        let nameLower = toolName.lowercased()
        let editToolNames: Set<String> = ["edit", "multiedit", "multi_edit", "write"]
        guard editToolNames.contains(nameLower) else { return [] }

        var paths: [String] = []
        if let path = input["file_path"]?.stringValue {
            paths.append(path)
        }
        if nameLower == "edit", let changes = input["changes"]?.arrayValue {
            for change in changes {
                if let obj = change.objectValue,
                   let path = obj["path"]?.stringValue {
                    paths.append(path)
                }
            }
        }

        return paths
    }

    /// Keep this turn's event processing ordered while the UI continues to run.
    /// A cancelled turn must never contribute snapshots to its replacement.
    func captureEditingFileSnapshots(_ paths: [String], for sessionKey: String) async {
        guard !paths.isEmpty, let streamID = sessionStates[sessionKey]?.activeStreamId else { return }
        let snapshots = await Self.readEditingFileSnapshots(paths)
        guard !Task.isCancelled, sessionStates[sessionKey]?.activeStreamId == streamID else { return }
        sessionStates[sessionKey]?.recordEditingFileSnapshots(snapshots)
    }

    @concurrent private static func readEditingFileSnapshots(_ paths: [String]) async -> [String: String?] {
        var snapshots: [String: String?] = [:]
        for path in paths where snapshots[path] == nil {
            if Task.isCancelled { break }
            // Keep a missing file as an explicit nil, so a later edit cannot
            // supply an incorrect original for a file created in this turn.
            snapshots.updateValue(try? String(contentsOfFile: path, encoding: .utf8), forKey: path)
        }
        return snapshots
    }
}
