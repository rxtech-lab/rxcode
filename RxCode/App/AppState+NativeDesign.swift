import Foundation
import RxCodeCore

extension AppState {
    // MARK: - Native Design Pipeline

    func launchNativeDesignRun(
        run: UUID,
        room: CodingPlanRoom,
        cwd: String,
        baseVersionID: UUID?,
        reworking: Bool,
        commentIDs: Set<UUID>,
        issues: [DesignIssue],
        message: String = "",
        history: String = ""
    ) {
        let baseVersion = baseVersionID.flatMap { id in room.designVersions.first(where: { $0.id == id }) } ?? room.designVersions.last
        let context = room.designContext(for: reworking ? baseVersion : nil)
        let old = reworking ? baseVersion?.mock : nil
        guard !reworking || old != nil else {
            finishDesignRun(room)
            return
        }
        room.prepareDesignSettings(context: context)
        let plan = room.plan
        let platform = room.resolvedDesignPlatform ?? .iOS
        room.designProgress = String(localized: "Writing screen outline…")
        room.designError = nil
        room.designTask = Task {
            defer { if room.designRunID == run { finishDesignRun(room, advanceQueue: !Task.isCancelled) } }
            do {
                let comments = room.lastDesignReworkRequest?.comments ?? room.designComments.filter { commentIDs.contains($0.id) }
                let carried = old.map { DesignMock.carryForward(comments: comments, to: $0) } ?? comments
                var feedback = carried.map { "Screen \($0.screenID), element \($0.nodeID) (\($0.nodeLabel)): \($0.text)" }
                feedback += issues.map { "Screen \($0.screenID ?? ""): \($0.message)" }
                if !message.isEmpty { feedback.append("Request: " + message) }
                let (mock, reply) = try await drawNativeDesign(
                    plan: plan, context: context, cwd: cwd, room: room, run: run, old: old, history: history,
                    feedback: feedback.joined(separator: "\n"), redraw: Set(carried.map(\.screenID) + issues.compactMap(\.screenID))
                )
                try Task.checkCancellation()
                guard room.designRunID == run else { return }
                let sent = commentIDs.union(room.designSteeredSubmissions.flatMap(\.commentIDs))
                let version = try threadStore.saveDesignVersion(mock, id: plan.designThreadID ?? UUID(), planID: plan.id, planVersionID: context.version?.id, platform: platform, sending: sent)
                let hasConversation = room.lastDesignReworkRequest != nil
                room.lastDesignReworkRequest = nil
                room.designCheckpoint = DesignCheckpoint()
                room.didPublishDesign(version)
                room.designComments = try threadStore.designComments(planID: plan.id)
                if hasConversation || reworking || !room.designToolCalls.isEmpty {
                    let published = String(localized: "Published v\(version.number).")
                    let text = [reply, published].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    try appendStudioMessage(.init(isUser: false, text: text, toolCalls: room.designToolCalls), to: \.designChat, room: room)
                }
            } catch {
                if room.designRunID == run && !Task.isCancelled { room.designError = error.localizedDescription }
            }
        }
    }

    private func drawNativeDesign(plan: CodingPlan, context: DesignPlanContext, cwd: String, room: CodingPlanRoom, run: UUID, old: DesignMock?,
                                  history: String, feedback: String, redraw requested: Set<String>) async throws -> (DesignMock, String) {
        // Screen turns return a single screen. Revisit the outline if new feedback arrived during drawing.
        drawing: while true {
            try Task.checkCancellation()
            var redraw = requested.union(room.designSteeredSubmissions.flatMap { $0.screenIDs(in: room) })
            let notes = feedback + room.designFollowUpFeedback
            var outline: DesignOutline
            if let saved = room.designCheckpoint.outline {
                outline = saved
            } else {
                room.designProgress = String(localized: "Writing screen outline…")
                let affected = old?.screens.filter { redraw.contains($0.id) } ?? []
                let prompt = old.map { context.designReworkPrompt(outline: .init($0), feedback: history + notes + "\n" + DesignReply.json(affected)) }
                    ?? (context.designOutlinePrompt + "\n" + history + notes)
                outline = try await designReply(prompt, plan: plan, cwd: cwd, room: room, run: run) { text in
                    let outline = try DesignReply.decode(DesignOutline.self, from: text)
                    try outline.check()
                    return outline
                }
                room.designCheckpoint = DesignCheckpoint(planVersionID: context.version?.id, outline: outline)
            }
            let reply = outline.reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            outline.reply = nil
            let followUpCount = room.designSteeredSubmissions.count
            redraw.formUnion(room.designSteeredSubmissions.flatMap { $0.screenIDs(in: room) })
            redraw.formUnion(outline.redrawScreenIDs ?? [])
            var screens = room.designCheckpoint.screens
            var used = Set<String>()
            let keys = Set(outline.initialState.keys)
            for screen in screens.values {
                _ = DesignMock.issues(in: screen, screenIDs: outline.screenIDs, stateKeys: keys, visited: &used)
            }
            let unchangedKeys = keys.filter { old?.initialState[$0] == outline.initialState[$0] }
            let unchangedDestinations = Set(outline.screens.filter { old?.screen($0.id)?.name == $0.name }.map(\.id))
            for entry in outline.screens where screens[entry.id] == nil && !redraw.contains(entry.id) {
                guard let prior = old?.screen(entry.id), prior.name == entry.name else { continue }
                var ids = used
                let problems = DesignMock.issues(in: prior, screenIDs: unchangedDestinations, stateKeys: unchangedKeys, visited: &ids)
                if !problems.contains(where: { $0.severity == .error }) { used = ids; screens[entry.id] = prior }
            }
            let pending = outline.screens.filter { screens[$0.id] == nil }
            for (index, entry) in pending.enumerated() {
                try Task.checkCancellation()
                room.designProgress = String(localized: "Drawing screen \(index + 1) of \(pending.count)")
                let prior = old?.screen(entry.id).map(DesignReply.json) ?? ""
                let prompt = context.designScreenPrompt(entry, outline: outline, feedback: feedback + room.designFollowUpFeedback + "\n" + prior)
                let existingIDs = used
                let screen: DesignMock.Screen = try await designReply(prompt, plan: plan, cwd: cwd, room: room, run: run) { text in
                    let screen = try DesignReply.decode(DesignMock.Screen.self, from: text)
                    guard screen.id == entry.id, screen.name == entry.name else { throw DesignFormatError("Expected screen \(entry.id) named \(entry.name).") }
                    var ids = existingIDs
                    if let error = DesignMock.issues(in: screen, screenIDs: outline.screenIDs, stateKeys: keys, visited: &ids).first(where: { $0.severity == .error }) {
                        throw DesignFormatError(error.message)
                    }
                    return screen
                }
                if room.designSteeredSubmissions.count != followUpCount {
                    room.designCheckpoint = DesignCheckpoint(planVersionID: context.version?.id)
                    continue drawing
                }
                _ = DesignMock.issues(in: screen, screenIDs: outline.screenIDs, stateKeys: keys, visited: &used)
                screens[entry.id] = screen
                room.designCheckpoint.screens[entry.id] = screen
                room.designCheckpoint.session = nil
                room.designCheckpoint.previousReply = ""
            }
            let mock = DesignMock(title: outline.title, startScreenID: outline.startScreenID,
                                  screens: outline.screens.compactMap { screens[$0.id] }, initialState: outline.initialState)
            return (mock, reply)
        }
    }

    func designReply<T>(_ original: String, plan: CodingPlan, cwd: String, room: CodingPlanRoom, run: UUID,
                                repairFailure: String? = nil,
                                validateText: @escaping @Sendable (String) throws -> Void = DesignReply.checkStreamingSize,
                                parse: @MainActor (String) async throws -> T) async throws -> T {
        var failure = repairFailure ?? room.lastDesignReworkRequest?.failure
        room.lastDesignReworkRequest?.failure = nil
        let initialSteerCount = repairFailure == nil ? room.designSteeredSubmissions.count : 0
        let settings = room.activeDesignSettings
        let model = settings?.model ?? plan.designModel
        for attempt in 0...1 {
            try Task.checkCancellation()
            let streamID = UUID()
            let session = room.designCheckpoint.session ?? PlanningSession()
            // ACP clients can silently open a new session. Stateless providers also need the reply in the prompt.
            let usesSessionHistory = session.id != nil && (model.provider == .codex || model.provider == .claudeCode)
            var receivedSession = false
            var prompt = original
            if let failure {
                let followUps = room.designSteeredSubmissions.dropFirst(initialSteerCount).map { $0.feedback(in: room) }
                let context = ([original] + followUps).joined(separator: "\n\n")
                prompt = CodingPlan.designRetryPrompt(context, error: DesignFormatError(failure),
                                                      previousReply: usesSessionHistory ? "" : room.designCheckpoint.previousReply)
            }
            room.designCheckpoint.session = session
            do {
                let earlier = room.designToolCalls
                let images = try await Task.detached(priority: .userInitiated) {
                    try settings?.providerImages() ?? []
                }.value
                let files = (settings?.files ?? []).filter { $0.type != "image" }.map { file in
                    if let text = file.textContent {
                        return Attachment(type: .text, name: file.name, textContent: file.name + "\n" + text)
                    }
                    return Attachment(dto: file)
                }
                let request = buildPromptWithAttachments(prompt, attachments: files)
                let reply = try await planningTurn(purpose: .design, model: model, prompt: request, cwd: cwd,
                                                   effort: settings == nil ? plan.designEffort : settings?.effort, images: images,
                                                   validateText: validateText, streamID: streamID, session: session, onSessionID: { id in
                    guard room.designRunID == run else { return }
                    receivedSession = true
                    room.designCheckpoint.session?.id = id
                }, onSteeringAvailable: { available in
                    guard room.designRunID == run, room.designInterruptID == nil else { return }
                    room.designSteeringStreamID = available ? streamID : nil
                    if available { self.steerQueuedDesign(room) }
                }) { turn in
                    guard room.designRunID == run else { return }
                    room.designToolCalls = earlier + turn.toolCalls
                    if !turn.text.isEmpty { room.designCheckpoint.previousReply = turn.text }
                }
                await finishDesignStream(room, run: run)
                try Task.checkCancellation()
                room.designToolCalls = earlier + reply.toolCalls
                room.designCheckpoint.previousReply = reply.text
                return try await parse(reply.text)
            } catch {
                await finishDesignStream(room, run: run)
                try Task.checkCancellation()
                // A provider may no longer have the saved session. Recover with the saved response.
                if session.id != nil && !receivedSession {
                    room.designCheckpoint.session = PlanningSession()
                } else {
                    failure = error.localizedDescription
                }
                guard attempt == 0 else { throw error }
            }
        }
        throw CancellationError()
    }

    private func finishDesignStream(_ room: CodingPlanRoom, run: UUID) async {
        guard room.designRunID == run else { return }
        room.designSteeringStreamID = nil
        await room.designSteerTask?.value
    }
}

private extension CodingPlanRoom {
    var designFollowUpFeedback: String {
        designSteeredSubmissions.map { "\n\nFollow-up: " + $0.feedback(in: self) }.joined()
    }
}

private extension DesignSubmission {
    func screenIDs(in room: CodingPlanRoom) -> [String] {
        room.designComments.filter { commentIDs.contains($0.id) }.map(\.screenID) + issues.compactMap(\.screenID)
    }
}
