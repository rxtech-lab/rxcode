import Foundation
import RxCodeCore

extension AppState {
    func loadDesigns(_ room: CodingPlanRoom) {
        guard !room.loadedDesigns else { return }
        do {
            room.designVersions = try threadStore.designVersions(planID: room.plan.id)
            room.designComments = try threadStore.designComments(planID: room.plan.id)
            // A legacy chat has no per-message version links. Keep it intact on the latest
            // version, or give an unfinished request its own ID so a retry can publish it.
            if room.plan.designThreadID == nil, room.plan.designChat != nil || room.plan.failedDesignRequest != nil {
                var updated = room.plan
                updated.designThreadID = updated.failedDesignRequest == nil ? room.designVersions.last?.id ?? UUID() : UUID()
                room.replacePlanKeepingRevision(updated)
            }
            room.loadedDesigns = true
        } catch { room.designError = error.localizedDescription }
    }

    func setDesignModel(_ model: AgentModel?, room: CodingPlanRoom) throws {
        guard room.runID == nil, !room.isHandingOff else { throw DesignFormatError("Wait for the current turn to finish.") }
        guard model?.key != room.plan.designModelOverride?.key else { return }
        var updated = room.plan
        room.designFileError = nil
        updated.designModelOverride = model
        try threadStore.saveCodingPlan(updated, notifying: false)
        room.replacePlanKeepingRevision(updated)
    }

    func setDesignEffort(_ effort: String?, room: CodingPlanRoom) throws {
        guard room.runID == nil, !room.isHandingOff else { throw DesignFormatError("Wait for the current turn to finish.") }
        guard effort != room.plan.designEffort else { return }
        let model = room.plan.designModel
        if let effort, !reasoningLevels(for: model.provider, model: model.id).contains(where: { $0.id == effort }) {
            throw DesignFormatError("The selected model no longer offers this thinking level.")
        }
        var updated = room.plan
        var efforts = updated.designEffortsByModel ?? [:]
        efforts[model.key] = effort
        updated.designEffortsByModel = efforts.isEmpty ? nil : efforts
        try threadStore.saveCodingPlan(updated, notifying: false)
        room.replacePlanKeepingRevision(updated)
    }

    func approveDesign(_ id: UUID, room: CodingPlanRoom) throws {
        guard room.canRunDesign, let saved = try threadStore.designVersion(id: id), saved.planID == room.plan.id else {
            throw DesignFormatError("Wait for the current turn and select a published design.")
        }
        guard room.plan.approvedDesignVersionID != id else { return }
        var updated = room.plan
        updated.approvedDesignVersionID = id
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
    }

    func addDesignComment(_ comment: DesignComment, room: CodingPlanRoom) throws {
        guard comment.planID == room.plan.id else { throw DesignFormatError("This element belongs to another plan.") }
        try threadStore.saveDesignComment(comment)
        room.designComments = try threadStore.designComments(planID: room.plan.id)
    }

    func deleteDesignComment(_ id: UUID, room: CodingPlanRoom) throws {
        try threadStore.deleteDesignComment(id)
        room.designComments = try threadStore.designComments(planID: room.plan.id)
    }

    /// One-time platform confirmation. Synchronously checks no version or active run exists,
    /// saves the platform, reserves `designRunID`, opens/focuses the studio, and launches creation.
    @discardableResult
    func confirmDesignPlatform(
        _ platform: DesignPlatform,
        mode: DesignCreationMode,
        room: CodingPlanRoom,
        cwd: String,
        openStudio: () -> Void = {}
    ) throws -> Bool {
        loadDesigns(room)
        guard room.loadedDesigns, room.designVersions.isEmpty, room.designRunID == nil, room.canRunDesign else {
            return false
        }
        var updated = room.plan
        updated.designPlatform = platform
        updated.startDesignThread()
        try threadStore.saveCodingPlan(updated)
        room.plan = updated
        room.awaitingDesignPlatform = false
        room.lastDesignCreationMode = mode
        room.lastDesignReworkRequest = nil
        room.designError = nil

        let run = UUID()
        room.designRunID = run
        openStudio()

        switch (platform, mode) {
        case (.web, .startFromScratch):
            room.skipsDesignDraft = true
            launchWebStarterRun(run: run, room: room)
        case (.web, .draftWithAgent):
            launchWebAgentRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        case (_, .startFromScratch):
            do {
                try publishNativeScratchVersion(room: room, platform: platform)
            } catch {
                finishDesignRun(room)
                throw error
            }
            finishDesignRun(room)
        case (_, .draftWithAgent):
            launchNativeDesignRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        }
        return true
    }

    /// The agent asked for a design by adding its block to the plan.
    /// Waits for a saved platform choice before starting asynchronous drafting.
    func draftDesignIfRequested(room: CodingPlanRoom, cwd: String) {
        guard room.canRunDesign, !room.skipsDesignDraft, room.designError == nil, room.plan.failedDesignRequest == nil,
              room.plan.lastError == nil,
              room.plan.nextStep == nil, room.plan.approvedVersionID == nil, let version = room.plan.versions.last,
              PlanVisualBlock.first(.designStudio, in: version.markdown) != nil else { return }
        loadDesigns(room)
        guard room.loadedDesigns, room.designVersions.isEmpty else { return }
        guard let platform = room.plan.designPlatform else {
            room.awaitingDesignPlatform = true
            return
        }
        room.awaitingDesignPlatform = false
        room.lastDesignCreationMode = .draftWithAgent
        room.designLaunchPlanVersionID = version.id
        generateDesign(room: room, cwd: cwd, platform: platform)
        room.isDraftingDesign = room.designRunID != nil
    }

    /// Replaces an unfinished first draft. It starts again when the debate settles.
    func cancelDesignDraft(_ room: CodingPlanRoom) {
        guard room.isDraftingDesign else { return }
        room.designTask?.cancel()
        finishDesignRun(room)
    }

    /// The user stopped the current design turn.
    func stopDesign(_ room: CodingPlanRoom) {
        if room.isDraftingDesign { room.skipsDesignDraft = true }
        room.designInterruptID = nil
        room.designTask?.cancel()
        finishDesignRun(room)
    }

    func finishDesignRun(_ room: CodingPlanRoom, advanceQueue: Bool = false) {
        let hasProgress = room.designCheckpoint.session != nil || room.designCheckpoint.outline != nil
        if let error = room.designError, room.lastDesignReworkRequest != nil || hasProgress {
            var updated = room.plan
            var request = room.lastDesignReworkRequest ?? .init(
                baseVersionID: nil, commentIDs: [], issues: [], message: "", history: "", settings: room.activeDesignSettings
            )
            request.failure = error
            request.checkpoint = room.designCheckpoint
            room.lastDesignReworkRequest = request
            updated.failedDesignRequest = request
            let message = PlanStudioMessage(isUser: false, text: error, toolCalls: room.designToolCalls)
            updated.designChat = (updated.designChat ?? []) + [message]
            do { try saveDesignConversation(updated, room: room) }
            catch {
                room.replacePlanKeepingRevision(updated)
                room.designError = "Could not save the failed design request. " + error.localizedDescription
            }
        } else if room.plan.failedDesignRequest != nil && room.lastDesignReworkRequest == nil {
            var updated = room.plan
            updated.failedDesignRequest = nil
            do { try saveDesignConversation(updated, room: room) }
            catch { room.designError = error.localizedDescription }
        }
        room.designCheckpoint = DesignCheckpoint()
        room.activeDesignSettings = nil
        room.designRunID = nil
        room.designTask = nil
        room.designProgress = nil
        room.designToolCalls = []
        room.isDraftingDesign = false
        room.designSteeringStreamID = nil
        room.designSteeredSubmissions = []
        let nextID = room.designInterruptID
        room.designInterruptID = nil
        if advanceQueue || nextID != nil { startQueuedDesign(room, id: nextID) }
    }

    /// Publishes a blank starter for the saved platform as the next version. Earlier versions stay in the version menu.
    func startDesignFromScratch(room: CodingPlanRoom, cwd: String = "") throws {
        loadDesigns(room)
        guard room.loadedDesigns, room.canRunDesign else { throw DesignFormatError("Wait for the current turn to finish.") }
        let platform = room.resolvedDesignPlatform ?? .iOS
        try startDesignThread(room)
        room.lastDesignCreationMode = .startFromScratch
        room.lastDesignReworkRequest = nil
        room.skipsDesignDraft = true
        room.designError = nil
        if platform == .web {
            let run = UUID()
            room.designRunID = run
            launchWebStarterRun(run: run, room: room)
            return
        }
        try publishNativeScratchVersion(room: room, platform: platform)
    }

    private func publishNativeScratchVersion(room: CodingPlanRoom, platform: DesignPlatform) throws {
        let screen = DesignMock.Screen(id: "screen-1", name: String(localized: "Screen 1"), root: .init(id: "screen-1-root", kind: .vstack))
        let mock = DesignMock(title: String(localized: "Untitled Mock UI"), startScreenID: screen.id, screens: [screen])
        let version = try threadStore.saveDesignVersion(mock, id: room.plan.designThreadID ?? UUID(), planID: room.plan.id, planVersionID: room.designContext().version?.id, platform: platform)
        room.skipsDesignDraft = true
        room.designError = nil
        room.didPublishDesign(version)
        room.designComments = try threadStore.designComments(planID: room.plan.id)
    }

    private func startDesignThread(_ room: CodingPlanRoom) throws {
        var updated = room.plan
        updated.startDesignThread()
        try saveDesignConversation(updated, room: room)
    }

    func generateDesign(room: CodingPlanRoom, cwd: String, platform: DesignPlatform? = nil) {
        guard room.canRunDesign else { return }
        loadDesigns(room)
        guard room.loadedDesigns else { return }
        do { try startDesignThread(room) }
        catch { room.designError = error.localizedDescription; return }
        let resolved = platform ?? room.resolvedDesignPlatform ?? .iOS
        room.lastDesignCreationMode = .draftWithAgent
        room.lastDesignReworkRequest = nil
        let run = UUID()
        room.designRunID = run
        if resolved == .web {
            launchWebAgentRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        } else {
            launchNativeDesignRun(run: run, room: room, cwd: cwd, baseVersionID: nil, reworking: false, commentIDs: [], issues: [])
        }
    }

    /// Reuses the saved platform and requested creation mode (or failed rework request) on Retry.
    func retryDesign(room: CodingPlanRoom, cwd: String) {
        guard room.canRunDesign else { return }
        loadDesigns(room)
        guard room.loadedDesigns else { return }
        if let failedRework = room.plan.failedDesignRequest ?? room.lastDesignReworkRequest {
            guard failedRework.baseVersionID.map({ base in room.designVersions.contains { $0.id == base } }) ?? true else {
                room.designError = "The original design version is unavailable."
                return
            }
            room.lastDesignReworkRequest = failedRework
            let platform = room.resolvedDesignPlatform ?? .iOS
            let run = UUID()
            room.designRunID = run
            let reworking = failedRework.baseVersionID != nil
            if platform == .web {
                launchWebAgentRun(
                    run: run,
                    room: room,
                    cwd: cwd,
                    baseVersionID: failedRework.baseVersionID,
                    reworking: reworking,
                    commentIDs: failedRework.commentIDs,
                    issues: failedRework.issues,
                    message: failedRework.message,
                    history: failedRework.history
                )
            } else {
                launchNativeDesignRun(
                    run: run,
                    room: room,
                    cwd: cwd,
                    baseVersionID: failedRework.baseVersionID,
                    reworking: reworking,
                    commentIDs: failedRework.commentIDs,
                    issues: failedRework.issues,
                    message: failedRework.message,
                    history: failedRework.history
                )
            }
            return
        }
        let mode = room.lastDesignCreationMode ?? .draftWithAgent
        switch mode {
        case .startFromScratch:
            do { try startDesignFromScratch(room: room, cwd: cwd) }
            catch { room.designError = error.localizedDescription }
        case .draftWithAgent:
            generateDesign(room: room, cwd: cwd)
        }
    }

    @discardableResult
    func reworkDesign(
        room: CodingPlanRoom,
        baseVersionID: UUID? = nil,
        commentIDs: Set<UUID>,
        issues: [DesignIssue] = [],
        message: String = "",
        cwd: String
    ) -> Bool {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard room.canSubmitDesign, !commentIDs.isEmpty || !issues.isEmpty || !message.isEmpty || !room.designFiles.isEmpty else { return false }
        let settings = DesignRequestSettings(model: room.plan.designModel, effort: room.plan.designEffort,
                                             baseID: baseVersionID ?? room.designVersions.last?.id, files: room.designFiles)
        do { try settings.validate() } catch { room.designFileError = error.localizedDescription; return false }
        let pinnedBaseID = settings.baseID
        let items = room.designComments.filter { commentIDs.contains($0.id) }
            .map { PlanStudioMessage.Item(id: $0.id, title: $0.nodeLabel, note: $0.text) }
            + issues.map { PlanStudioMessage.Item(id: UUID(), title: $0.message, note: "") }
        var updated = room.plan
        let submission = DesignSubmission(baseVersionID: pinnedBaseID, message: .init(isUser: true, text: message, items: items, settings: settings),
                                          commentIDs: commentIDs, issues: issues, cwd: cwd,
                                          comments: room.designComments.filter { commentIDs.contains($0.id) })
        updated.queuedDesignSubmissions = room.designQueue + [submission]
        do { try saveDesignConversation(updated, room: room) }
        catch { room.designError = error.localizedDescription; return false }
        room.designFiles = []
        room.designFileError = nil
        if room.designRunID != nil {
            steerQueuedDesign(room)
        } else {
            startQueuedDesign(room)
        }
        return true
    }

    func removeQueuedDesign(_ id: UUID, room: CodingPlanRoom) {
        guard !room.designIsSteering, room.designInterruptID == nil else { return }
        var updated = room.plan
        updated.queuedDesignSubmissions?.removeAll { $0.id == id }
        do { try saveDesignConversation(updated, room: room) }
        catch { room.designError = error.localizedDescription }
    }

    private func saveDesignConversation(_ plan: CodingPlan, room: CodingPlanRoom) throws {
        try threadStore.saveCodingPlan(plan, notifying: false)
        room.replacePlanKeepingRevision(plan)
    }

    func interruptAndSendDesign(_ id: UUID, room: CodingPlanRoom) {
        guard room.canSubmitDesign, !room.designIsSteering, room.designInterruptID == nil,
              room.designQueue.contains(where: { $0.id == id }) else { return }
        guard let task = room.designTask else { startQueuedDesign(room, id: id); return }
        room.designInterruptID = id
        room.designSteeringStreamID = nil
        room.designProgress = String(localized: "Stopping current response…")
        task.cancel()
    }

    private func startQueuedDesign(_ room: CodingPlanRoom, id: UUID? = nil) {
        guard room.canRunDesign, !room.designIsSteering,
              let submission = (id == nil ? room.designQueue.first : room.designQueue.first { $0.id == id }) else { return }
        let targetBaseID = submission.baseVersionID ?? room.designVersions.last?.id
        let failed = room.plan.failedDesignRequest
        // A typed or queued correction can resume the same draft, even before v1 exists.
        let continuation = failed?.baseVersionID == targetBaseID ? failed : nil
        var checkpoint = continuation?.checkpoint
        if continuation?.settings?.model.key != submission.message.settings?.model.key {
            checkpoint?.session = nil
        }
        var updated = room.plan
        if continuation == nil { updated.startDesignThread() }
        let history = PlanStudioMessage.history(updated.designChat)
        updated.deliverDesignSubmission(submission)
        do { try saveDesignConversation(updated, room: room) }
        catch { room.designError = error.localizedDescription; return }

        room.lastDesignReworkRequest = .init(
            baseVersionID: targetBaseID,
            commentIDs: submission.commentIDs,
            issues: submission.issues,
            message: submission.message.text,
            history: history,
            settings: submission.message.settings,
            comments: submission.comments,
            failure: continuation?.failure,
            checkpoint: checkpoint
        )
        let platform = room.resolvedDesignPlatform ?? .iOS
        let run = UUID()
        room.designRunID = run
        let reworking = targetBaseID != nil
        if platform == .web {
            launchWebAgentRun(
                run: run,
                room: room,
                cwd: submission.cwd,
                baseVersionID: targetBaseID,
                reworking: reworking,
                commentIDs: submission.commentIDs,
                issues: submission.issues,
                message: submission.message.text,
                history: history
            )
        } else {
            launchNativeDesignRun(
                run: run,
                room: room,
                cwd: submission.cwd,
                baseVersionID: targetBaseID,
                reworking: reworking,
                commentIDs: submission.commentIDs,
                issues: submission.issues,
                message: submission.message.text,
                history: history
            )
        }
    }

    func steerQueuedDesign(_ room: CodingPlanRoom) {
        guard let run = room.designRunID, let streamID = room.designSteeringStreamID,
              !room.designIsSteering, room.designInterruptID == nil,
              let submission = room.designQueue.first else { return }
        let latest = room.designVersions.last?.id
        let activeBase = room.lastDesignReworkRequest?.baseVersionID ?? latest
        guard (submission.baseVersionID ?? latest) == activeBase else { return }
        guard let active = room.activeDesignSettings, let selected = submission.message.settings,
              selected.model.key == active.model.key, selected.effort == active.effort, selected.files.isEmpty else { return }
        let backend = backend(for: active.model.provider)
        let prompt = "Apply this follow-up to the current design request. Keep the requested JSON response format.\n\n"
            + submission.feedback(in: room)
        let threadID = room.plan.designThreadID
        room.designIsSteering = true
        room.designSteerTask = Task {
            let delivered = await backend.steer(streamId: streamID, prompt: prompt)
            room.designIsSteering = false
            room.designSteerTask = nil
            guard delivered, room.plan.designThreadID == threadID else { return }

            if room.designRunID == run {
                room.designSteeredSubmissions.append(submission)
                let current = room.lastDesignReworkRequest
                room.lastDesignReworkRequest = .init(
                    baseVersionID: current?.baseVersionID,
                    commentIDs: (current?.commentIDs ?? []).union(submission.commentIDs),
                    issues: (current?.issues ?? []) + submission.issues,
                    message: [current?.message ?? "", submission.message.text].filter { !$0.isEmpty }.joined(separator: "\n\n"),
                    history: current?.history ?? "",
                    settings: current?.settings ?? room.activeDesignSettings,
                    comments: (current?.comments ?? []) + (submission.comments ?? [])
                )
            }
            var updated = room.plan
            updated.deliverDesignSubmission(submission)
            do { try saveDesignConversation(updated, room: room) }
            catch {
                room.replacePlanKeepingRevision(updated)
                room.designError = error.localizedDescription
            }
            if room.designRunID == run { steerQueuedDesign(room) }
        }
    }
}

extension DesignSubmission {
    func feedback(in room: CodingPlanRoom) -> String {
        let comments = room.designComments.filter { commentIDs.contains($0.id) }
        let notes = comments.map { note in
            let origin = note.webOriginSummary.map { " [\($0)]" } ?? ""
            return "Location \(note.screenID), element \(note.nodeID) (\(note.nodeLabel))\(origin): \(note.text)"
        }
        let findings = issues.map { "Location \($0.screenID ?? ""): \($0.message)" }
        return ([message.text] + notes + findings).filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

private extension CodingPlan {
    mutating func deliverDesignSubmission(_ submission: DesignSubmission) {
        queuedDesignSubmissions?.removeAll { $0.id == submission.id }
        designChat = (designChat ?? []) + [submission.message]
    }
}
