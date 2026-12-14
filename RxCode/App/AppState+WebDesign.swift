import Foundation
import RxCodeCore

extension AppState {
    func launchWebStarterRun(run: UUID, room: CodingPlanRoom) {
        let plan = room.plan
        let planVersionID = room.designContext().version?.id
        let storageRoot = threadStore.storageRootURL
        room.designProgress = String(localized: "Preparing Web starter…")
        room.designError = nil
        room.designTask = Task {
            defer { if room.designRunID == run { finishDesignRun(room, advanceQueue: !Task.isCancelled) } }
            var candidateServer: WebDesignPreviewServer?
            var verifiedPreview: WebDesignVerifiedPreview?
            do {
                let candidate = try await WebDesignBuilder.buildStarterCandidate(baseURL: storageRoot) { stage in
                    await MainActor.run {
                        guard room.designRunID == run else { return }
                        room.designProgress = stage
                    }
                }
                candidateServer = candidate.server
                try Task.checkCancellation()
                guard room.designRunID == run else {
                    candidate.server.stop(removeWorkingDirectory: true)
                    return
                }

                room.designProgress = String(localized: "Verifying rendered preview…")
                let verified = try await WebDesignRenderVerifier.verify(candidate: candidate, captureSnapshot: true)
                verifiedPreview = verified
                candidateServer = nil
                try Task.checkCancellation()
                guard room.designRunID == run else {
                    verified.release()
                    return
                }

                room.designProgress = String(localized: "Saving Web design version…")
                let versionID = plan.designThreadID ?? UUID()
                let metadata = try await Task.detached(priority: .userInitiated) {
                    try WebDesignBuilder.publishImmutableVersion(
                        baseURL: storageRoot,
                        planID: plan.id,
                        versionID: versionID,
                        candidate: candidate,
                        snapshotPNG: verified.snapshotPNG,
                        routeElementIDs: verified.routeElementIDs,
                        elementLabels: verified.elementLabels,
                        mode: .startFromScratch
                    )
                }.value
                guard !Task.isCancelled, room.designRunID == run else {
                    verified.release()
                    WebDesignStorage.deleteVersionArtifacts(sourceFolderPath: metadata.sourceFolderPath)
                    return
                }

                let saved = try threadStore.saveWebDesignVersion(id: versionID, metadata: metadata, planID: plan.id, planVersionID: planVersionID)
                WebDesignPreparedRegistry.shared.store(verified, for: saved.id, planID: plan.id)
                verifiedPreview = nil
                room.designError = nil
                room.lastDesignReworkRequest = nil
                room.didPublishDesign(saved)
                room.designComments = try threadStore.designComments(planID: plan.id)
            } catch {
                verifiedPreview?.release()
                candidateServer?.stop(removeWorkingDirectory: true)
                if room.designRunID == run && !Task.isCancelled {
                    room.designError = error.localizedDescription
                }
            }
        }
    }

    func launchWebAgentRun(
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
        let designPlan = room.designContext(for: reworking ? baseVersion : nil)
        let baseWeb = reworking ? baseVersion?.web : nil
        guard !reworking || baseWeb != nil else {
            finishDesignRun(room)
            return
        }
        room.prepareDesignSettings(context: designPlan)
        let plan = room.plan
        let storageRoot = threadStore.storageRootURL
        room.designProgress = String(localized: "Checking Bun…")
        room.designError = nil
        room.designTask = Task {
            defer { if room.designRunID == run { finishDesignRun(room, advanceQueue: !Task.isCancelled) } }
            var candidateServer: WebDesignPreviewServer?
            var verifiedPreview: WebDesignVerifiedPreview?
            do {
                // Provision the runtime before invoking the agent.
                _ = try WebDesignTemplate.resolveDirectory()
                _ = try await WebDesignToolchain.discover { stage in
                    await MainActor.run {
                        guard room.designRunID == run else { return }
                        room.designProgress = stage
                    }
                }
                try Task.checkCancellation()
                guard room.designRunID == run else { return }

                room.designProgress = reworking
                    ? String(localized: "Refining website files…")
                    : String(localized: "Drafting website files…")

                let prompt: String
                let baseSourceURL: URL?
                if let baseWeb {
                    let sourceURL = URL(fileURLWithPath: baseWeb.sourceFolderPath, isDirectory: true)
                    baseSourceURL = sourceURL
                    let comments = room.lastDesignReworkRequest?.comments ?? room.designComments.filter { commentIDs.contains($0.id) }
                    let carried = WebDesignVersionMetadata.carryForward(comments: comments, to: baseWeb)
                    var feedbackLines = carried.map { note in
                        let origin = note.webOriginSummary.map { " [\($0)]" } ?? ""
                        return "Page \(note.screenID), element \(note.nodeID) (\(note.nodeLabel))\(origin): \(note.text)"
                    }
                    feedbackLines += issues.map { "Page \($0.screenID ?? "/"): \($0.message)" }
                    if !message.isEmpty { feedbackLines.append("Request: " + message) }
                    let summary = await Task.detached(priority: .userInitiated) {
                        Self.summarizeWebSourceFiles(in: sourceURL, paths: baseWeb.fileFingerprints.keys.sorted())
                    }.value
                    let feedback = feedbackLines.joined(separator: "\n")
                    prompt = designPlan.webDesignReworkPrompt(
                        baseMetadata: baseWeb,
                        existingFilesSummary: summary,
                        feedback: history + feedback
                    )
                } else {
                    baseSourceURL = nil
                    prompt = designPlan.webDesignDraftPrompt + "\n" + history + message
                }

                let site = await Task.detached(priority: .userInitiated) {
                    WebDesignWorkspace.websiteContext(cwd: cwd)
                }.value
                try Task.checkCancellation()
                if !site.isEmpty {
                    room.designToolCalls.append(ToolCall(id: UUID().uuidString, name: "Read",
                        input: ["file_path": .string(cwd)], result: site))
                }
                let context = site.isEmpty ? prompt : prompt + "\n\nLocal website source excerpts:\n" + site
                var generated: [String: (prompt: String, data: Data)] = [:]
                @MainActor func buildCandidate(repairing failure: WebDesignBuildError? = nil) async throws -> WebDesignBuiltCandidate {
                    let (payload, importedImages) = try await designReply(
                        context, plan: plan, cwd: cwd, room: room, run: run,
                        repairFailure: failure?.routeRepairPrompt,
                        validateText: WebDesignCandidatePayload.checkStreamingSize
                    ) { text in
                        let payload = try WebDesignCandidatePayload.decode(from: text)
                        if let failure {
                            let paths = Set(payload.routes.map(\.path))
                            let omitted = failure.missingRoutes.filter { !paths.contains($0) }
                            guard omitted.isEmpty else {
                                throw DesignFormatError("Restore and implement the omitted routes: \(omitted.joined(separator: ", ")).")
                            }
                        }
                        let importedImages = try await Task.detached {
                            if baseSourceURL == nil { try payload.validateDraft() }
                            return try WebDesignWorkspace.importImages(payload.images ?? [], cwd: cwd, baseSourceFolder: baseSourceURL)
                        }.value
                        return (payload, importedImages)
                    }
                    let images = try await resolveWebImages(payload.images ?? [], imported: importedImages,
                                                            generated: &generated, room: room, run: run)
                    try Task.checkCancellation()
                    guard room.designRunID == run else { throw CancellationError() }

                    return try await WebDesignBuilder.buildAgentCandidate(
                        baseURL: storageRoot,
                        baseSourceFolder: baseSourceURL,
                        payload: payload,
                        imageData: images
                    ) { stage in
                        await MainActor.run {
                            guard room.designRunID == run else { return }
                            room.designProgress = stage
                        }
                    }
                }

                let candidate: WebDesignBuiltCandidate
                do {
                    candidate = try await buildCandidate()
                } catch let error as WebDesignBuildError where !error.missingRoutes.isEmpty {
                    try Task.checkCancellation()
                    guard room.designRunID == run else { return }
                    room.designProgress = "Repairing missing pages…"
                    // A second failure remains available for manual Retry.
                    candidate = try await buildCandidate(repairing: error)
                }
                candidateServer = candidate.server
                try Task.checkCancellation()
                guard room.designRunID == run else {
                    candidate.server.stop(removeWorkingDirectory: true)
                    return
                }

                room.designProgress = String(localized: "Verifying rendered preview…")
                let verified = try await WebDesignRenderVerifier.verify(candidate: candidate, verifyAgentDraft: true)
                verifiedPreview = verified
                candidateServer = nil
                try Task.checkCancellation()
                guard room.designRunID == run else {
                    verified.release()
                    return
                }

                room.designProgress = String(localized: "Saving Web design version…")
                let versionID = plan.designThreadID ?? UUID()
                let metadata = try await Task.detached(priority: .userInitiated) {
                    try WebDesignBuilder.publishImmutableVersion(
                        baseURL: storageRoot,
                        planID: plan.id,
                        versionID: versionID,
                        candidate: candidate,
                        snapshotPNG: verified.snapshotPNG,
                        routeElementIDs: verified.routeElementIDs,
                        elementLabels: verified.elementLabels
                    )
                }.value
                guard !Task.isCancelled, room.designRunID == run else {
                    verified.release()
                    WebDesignStorage.deleteVersionArtifacts(sourceFolderPath: metadata.sourceFolderPath)
                    return
                }

                let sent = commentIDs.union(room.designSteeredSubmissions.flatMap(\.commentIDs))
                let saved = try threadStore.saveWebDesignVersion(id: versionID, metadata: metadata, planID: plan.id, planVersionID: designPlan.version?.id, sending: sent)
                WebDesignPreparedRegistry.shared.store(verified, for: saved.id, planID: plan.id)
                verifiedPreview = nil
                room.designError = nil
                let hasConversation = room.lastDesignReworkRequest != nil
                room.lastDesignReworkRequest = nil
                room.designCheckpoint = DesignCheckpoint()
                room.didPublishDesign(saved)
                room.designComments = try threadStore.designComments(planID: plan.id)
                if hasConversation || reworking || !room.designToolCalls.isEmpty {
                    let reply = candidate.reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let published = String(localized: "Published v\(saved.number).")
                    let text = [reply, published].filter { !$0.isEmpty }.joined(separator: "\n\n")
                    try appendStudioMessage(.init(isUser: false, text: text, toolCalls: room.designToolCalls), to: \.designChat, room: room)
                }
            } catch {
                verifiedPreview?.release()
                candidateServer?.stop(removeWorkingDirectory: true)
                if room.designRunID == run && !Task.isCancelled {
                    room.designError = error.localizedDescription
                }
            }
        }
    }

    private nonisolated static func summarizeWebSourceFiles(in sourceURL: URL, paths: [String]) -> String {
        let assets = paths.filter { $0.hasPrefix("public/") }
        var sections = ["Existing public assets:\n" + assets.joined(separator: "\n")]
        var remaining = 120_000
        for rel in paths where rel.hasPrefix("src/") && remaining > 0 {
            guard let fileURL = try? WebDesignFingerprints.resolveFileURL(relativePath: rel, inside: sourceURL),
                  let handle = try? FileHandle(forReadingFrom: fileURL) else { continue }
            defer { try? handle.close() }
            guard let bytes = try? handle.read(upToCount: min(remaining, 40_000)) else { continue }
            remaining -= bytes.count
            sections.append("--- \(rel) ---\n" + String(decoding: bytes, as: UTF8.self))
        }
        return sections.joined(separator: "\n\n")
    }

    private func resolveWebImages(_ images: [WebDesignCandidatePayload.ImageAsset], imported: [String: Data],
                                  generated: inout [String: (prompt: String, data: Data)],
                                  room: CodingPlanRoom, run: UUID) async throws -> [String: Data] {
        var resolved = imported
        for image in images {
            try Task.checkCancellation()
            if let prompt = image.prompt, image.projectPath == nil {
                if let previous = generated[image.path], previous.prompt == prompt {
                    resolved[image.path] = previous.data
                    continue
                }
                room.designProgress = "Generating \(image.path)…"
                let arguments: JSONValue = .object(["kind": .string("image"), "prompt": .string(prompt)])
                let id = UUID().uuidString
                room.designToolCalls.append(ToolCall(id: id, name: "ide__generate_media", input: arguments.objectValue ?? [:]))
                let output = try await handleMediaTool(name: "ide__generate_media", arguments: arguments, sessionKey: run.uuidString)
                try Task.checkCancellation()
                guard let path = output["savedPath"]?.stringValue else { throw DesignFormatError("Image generation returned no file.") }
                let data = try await Task.detached {
                    try WebDesignWorkspace.generatedPNG(at: URL(fileURLWithPath: path))
                }.value
                generated[image.path] = (prompt, data)
                resolved[image.path] = data
                if let index = room.designToolCalls.firstIndex(where: { $0.id == id }) {
                    room.designToolCalls[index].result = image.path
                }
            }
        }
        return resolved
    }
}
