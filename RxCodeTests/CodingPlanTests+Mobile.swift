import AppKit
import PDFKit
import RxCodeChatKit
import XCTest
import RxCodeCore
import RxCodeSync
@testable import RxCode

extension CodingPlanTests {
    func testDesignOnlyChangesKeepMobileRevisionAndDebatePrivate() async throws {
        let room = try savedDesignRoom(), mock = try designFixture()
        let initial = room.revision
        var notifications = 0
        state.threadStore.onCodingPlansChanged = { notifications += 1 }
        let speaker = backend(.codex)
        await answer(fenced(DesignOutline(mock).json), using: speaker)
        for screen in mock.screens { await answer(fenced(DesignReply.json(screen)), using: speaker) }
        state.generateDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        let version = try XCTUnwrap(room.designVersions.first)
        try state.addDesignComment(.init(planID: room.plan.id, versionID: version.id, screenID: "home", nodeID: "favorites",
                                         nodeLabel: "", text: "Private design feedback"), room: room)
        XCTAssertEqual(room.revision, initial)
        XCTAssertEqual(notifications, 0)
        let data = try await state.performMobileDebate(.read(sessionID: room.plan.id.uuidString, knownRevision: nil))
        let snapshot = String(decoding: data, as: UTF8.self)
        for text in ["rxdesign", "Private design feedback", "Favorites only", "Drawing screen"] { XCTAssertFalse(snapshot.contains(text)) }
        try state.approveDesign(version.id, room: room)
        try state.approveDesign(version.id, room: room)
        XCTAssertNotEqual(room.revision, initial)
        XCTAssertEqual(notifications, 1)
    }

    func testPairedDebateCreationHistoryAndMessageRetry() async throws {
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let speaker = backend(.acp)
        await answer("First draft", using: speaker)
        await answer("Finished plan", using: speaker)
        let create = DebateRequest.create(id: UUID(), projectID: project.id, goal: "Plan backups", planner: model,
                                          host: nil, reviewers: [])
        let decoder = JSONDecoder()
        let data = try await state.performMobileDebate(create)
        let summary = try decoder.decode(SessionSummary.self, from: data)
        XCTAssertEqual(summary.threadLabel, ChatSession.codingPlanLabel)
        let retry = try await state.performMobileDebate(create)
        XCTAssertEqual(try decoder.decode(SessionSummary.self, from: retry).id, summary.id)
        XCTAssertEqual(state.taskBoard(for: project.id).tasks.map(\.sessionKey), [summary.id])
        let room = try XCTUnwrap(state.codingPlanRoom(for: summary.id))
        await room.task?.value
        let read = try await state.performMobileDebate(.read(sessionID: summary.id, knownRevision: nil))
        let before = try decoder.decode(DebateSnapshot.self, from: read)
        XCTAssertEqual(before.messages?.map(\.text), ["First draft", "Finished plan"])
        XCTAssertEqual(before.versions?.map(\.markdown), ["First draft", "Finished plan"])
        XCTAssertEqual(before.messages?.map(\.versionID), before.versions?.map(\.id))
        XCTAssertEqual(before.canResume, false)
        do {
            _ = try await state.performMobileDebate(.resume(sessionID: summary.id))
            XCTFail("A finished debate has nothing to resume")
        } catch {}
        let unchanged = try await state.performMobileDebate(.read(sessionID: summary.id, knownRevision: before.revision))
        let unchangedSnapshot = try decoder.decode(DebateSnapshot.self, from: unchanged)
        XCTAssertNil(unchangedSnapshot.messages)
        XCTAssertNil(unchangedSnapshot.versions)
        await answer("Use local storage", using: speaker)
        let followUp = DebateRequest.message(sessionID: summary.id, id: UUID(), text: "Where?")
        _ = try await state.performMobileDebate(followUp)
        _ = try await state.performMobileDebate(followUp)
        await room.task?.value
        state.codingPlanRooms.removeAll()
        let reload = try await state.performMobileDebate(.read(sessionID: summary.id, knownRevision: before.revision))
        let after = try decoder.decode(DebateSnapshot.self, from: reload)
        XCTAssertEqual(after.messages?.map(\.text), ["First draft", "Finished plan", "Where?", "Use local storage"])
        XCTAssertEqual(state.allSessionSummaries.count, 1)
        XCTAssertNil(window.currentSessionId)
    }

    func testPairedDebateSideChatUsesSelectedPlanWithoutChangingDebate() async throws {
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let speaker = backend(.acp)
        await answer("Save backups to disk.", using: speaker)
        await answer("Use cloud backups.", using: speaker)
        let id = try await state.startCodingPlan(goal: "Plan backups", source: "",
            configuration: .init(planner: model, reviewers: []), project: project,
            worktreePath: nil, worktreeBranch: nil, in: window)
        let room = try XCTUnwrap(state.codingPlanRoom(for: id))
        await room.task?.value
        let decoder = JSONDecoder()
        let data = try await state.performMobileDebate(.read(sessionID: id, knownRevision: nil))
        let snapshot = try decoder.decode(DebateSnapshot.self, from: data)
        XCTAssertEqual(snapshot.canSideChat, true)
        let draft = try XCTUnwrap(snapshot.versions?.first)

        let resultID = UUID().uuidString
        await speaker.enqueueScript([.systemInit(sessionId: resultID), .assistantText("On disk."), .result(sessionId: resultID)],
                                    forCwd: repo.path)
        let question = "Where would the draft store data?"
        let request = DebateRequest.sideChat(sessionID: id, versionID: draft.id, text: question)
        let decoded = try decoder.decode(DebateRequest.self, from: JSONEncoder().encode(request))
        let reply = try await state.performMobileDebate(decoded)
        let chat = try decoder.decode(SessionSummary.self, from: reply)
        XCTAssertNotEqual(chat.id, id)
        XCTAssertEqual(chat.projectId, project.id)
        XCTAssertEqual(chat.parentThreadId, id)
        XCTAssertEqual(chat.threadLabel, ChatSession.sideChatLabel)
        await state.sessionStates[state.resolveCurrentSessionId(chat.id)]?.streamTask?.value
        let prompt = await speaker.receivedRequests.last?.prompt
        XCTAssertTrue(prompt?.contains(draft.markdown) == true)
        XCTAssertTrue(prompt?.contains(question) == true)
        let key = state.resolveCurrentSessionId(chat.id)
        XCTAssertEqual(state.sessionStates[key]?.messages.first(where: { $0.role == .user })?.content, question)
        XCTAssertFalse(prompt?.contains("Use cloud backups.") == true)
        let followUp = WindowState()
        followUp.selectedProject = project
        followUp.currentSessionId = key
        let context = try XCTUnwrap(state.sideChatContext(in: followUp))
        XCTAssertTrue(context.contains(draft.markdown))
        XCTAssertFalse(context.contains("Use cloud backups."))
        XCTAssertEqual(window.currentSessionId, id)
        XCTAssertEqual(room.revision, snapshot.revision)
        XCTAssertNil(room.plan.approvedVersionID)
    }

    private func queuedPlanQuestions() async throws -> (String, CodingPlan.Version, MockAgentBackend) {
        let room = try savedDesignRoom(markdown: "Save a local copy.")
        let draft = try XCTUnwrap(room.plan.versions.first)
        room.plan.finish(.reconcile, text: "Save a remote copy.")
        let parent = room.plan.id.uuidString
        let id = UUID().uuidString
        let chat = ChatSession(id: id, projectId: project.id, title: "Backup questions", messages: [],
                               agentProvider: .codex, model: planner.id, parentThreadId: parent,
                               threadLabel: ChatSession.sideChatLabel)
        state.threadStore.upsert(chat.summary)
        state.allSessionSummaries = [chat.summary, try XCTUnwrap(state.threadStore.fetch(id: parent)).toSummary()]
        let speaker = backend(.codex)
        await speaker.setAcceptsSteering(true)
        window.currentSessionId = id
        window.sideChatParentSessionID = parent
        state.updateState(id) {
            $0.isStreaming = true
            $0.activeStreamId = UUID()
            $0.agentProvider = .codex
        }
        window.sideChatPlanVersionID = draft.id
        state.enqueueMessage(text: "Which disk?", attachments: [.selection("local copy")], in: window)
        window.sideChatPlanVersionID = nil
        state.enqueueMessage(text: "Which server?", attachments: [], in: window)
        let queue = state.threadStore.loadQueue(sessionKey: id)
        XCTAssertEqual(queue.map(\.sideChatPlanVersionID), [draft.id, nil])
        return (id, draft, speaker)
    }

    func testQueuedPlanQuestionsKeepTheirOwnVersionsWhenSteeredOrFlushed() async throws {
        let (id, draft, speaker) = try await queuedPlanQuestions()
        let first = try XCTUnwrap(state.threadStore.loadQueue(sessionKey: id).first)
        let delivered = await state.steerQueuedMessage(id: first.id, in: window)
        XCTAssertTrue(delivered)
        let steered = await speaker.steeredPrompts.last
        XCTAssertTrue(steered?.contains(draft.markdown) == true)
        XCTAssertTrue(steered?.contains(Attachment.selection("local copy").promptContext) == true)
        XCTAssertFalse(steered?.contains("Save a remote copy.") == true)
        XCTAssertEqual(state.stateForSession(id).messages.last?.content, "Which disk?")
        XCTAssertEqual(state.threadStore.fetch(id: id)?.sideChatPlanVersionID, draft.id)

        state.updateState(id) {
            $0.isStreaming = false
            $0.activeStreamId = nil
        }
        await speaker.enqueueScript([.assistantText("Use cloud storage."), .result(sessionId: id)], forCwd: repo.path)
        await state.flushNextQueuedMessageIfNeeded(sessionID: id)
        await state.sessionStates[id]?.streamTask?.value
        let flushed = await speaker.receivedRequests.last?.prompt
        XCTAssertTrue(flushed?.contains("Save a remote copy.") == true)
        XCTAssertTrue(flushed?.contains("Which server?") == true)
        XCTAssertFalse(flushed?.contains(draft.markdown) == true)
        XCTAssertNil(state.threadStore.fetch(id: id)?.sideChatPlanVersionID)
        XCTAssertTrue(state.threadStore.loadQueue(sessionKey: id).isEmpty)
    }

    func testSteerAllPlanQuestionsPreservesEachRevision() async throws {
        let (id, draft, speaker) = try await queuedPlanQuestions()
        let delivered = await state.steerAllQueuedAsOne(in: window)
        XCTAssertTrue(delivered)
        let prompts = await speaker.steeredPrompts
        XCTAssertEqual(prompts.count, 1)
        try checkCombinedQuestions(prompts.first, id: id, draft: draft)
    }

    func testSendAllPlanQuestionsPreservesEachRevision() async throws {
        let (id, draft, speaker) = try await queuedPlanQuestions()
        state.updateState(id) {
            $0.isStreaming = false
            $0.activeStreamId = nil
        }
        await speaker.enqueueScript([.assistantText("Use both."), .result(sessionId: id)], forCwd: repo.path)
        await state.sendAllQueuedAsOne(in: window)
        await state.sessionStates[id]?.streamTask?.value
        let requests = await speaker.receivedRequests
        XCTAssertEqual(requests.count, 1)
        try checkCombinedQuestions(requests.first?.prompt, id: id, draft: draft)
    }

    private func checkCombinedQuestions(_ prompt: String?, id: String, draft: CodingPlan.Version) throws {
        let prompt = try XCTUnwrap(prompt)
        XCTAssertTrue(prompt.contains("For queued question 1:\n\(draft.title)\n\(draft.markdown)"))
        XCTAssertTrue(prompt.contains("For queued question 2:"))
        XCTAssertTrue(prompt.contains("Save a remote copy."))
        XCTAssertTrue(prompt.contains(Attachment.selection("local copy").promptContext))
        let text = "Which disk?\n\nWhich server?"
        XCTAssertTrue(prompt.hasSuffix(text))
        XCTAssertEqual(state.stateForSession(id).messages.filter { $0.role == .user }.map(\.content), [text])
        XCTAssertTrue(state.threadStore.loadQueue(sessionKey: id).isEmpty)
        XCTAssertTrue(window.messageQueue.isEmpty)
    }

    func testPlanSideChatKeepsItsSessionWhenAnInactiveTabIsPromoted() throws {
        let room = try savedDesignRoom(model: reviewer)
        let parent = room.plan.id.uuidString
        state.allSessionSummaries = [try XCTUnwrap(state.threadStore.fetch(id: parent)).toSummary()]
        window.currentSessionId = parent
        state.registerLiveWindow(window)
        let tab = window.inspectorLayout.tabs.revealSideChat(for: parent)
        let chat = try XCTUnwrap(window.inspectorLayout.tabs.tab(tab)?.kind.sideChat)
        let session = InspectorChatStore().configuredSession(for: tab, chat: chat, appState: state, mainWindow: window)
        XCTAssertEqual(session.window.sessionAgentProvider, reviewer.provider)
        XCTAssertEqual(session.window.sessionModel, reviewer.id)
        let pending = "pending-\(UUID())"
        let permanent = UUID().uuidString
        window.inspectorLayout.tabs.setSideChatSession(pending, for: tab)
        window.inspectorLayout.tabs.open(.changes)
        state.promoteStreamingThread(from: pending, to: permanent, cwd: repo.path, in: session.window)
        XCTAssertEqual(window.inspectorLayout.tabs.tab(tab)?.kind.sideChat?.sessionID, permanent)
        XCTAssertEqual(window.currentSessionId, parent)
    }

    func testPairedDebateSideChatRejectsInvalidRequests() async throws {
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let room = try savedDesignRoom(model: model)
        let id = room.plan.id.uuidString
        let invalid: [DebateRequest] = [
            .sideChat(sessionID: id, versionID: nil, text: " \n "),
            .sideChat(sessionID: id, versionID: UUID(), text: "What changed?"),
            .sideChat(sessionID: UUID().uuidString, versionID: nil, text: "What changed?")
        ]
        for request in invalid {
            do {
                _ = try await state.performMobileDebate(request)
                XCTFail("An invalid request must not start a side chat")
            } catch AppState.MobileRemoteConfigError.invalidRequest {}
        }
        XCTAssertFalse(state.allSessionSummaries.contains(where: \.isSideChat))
    }

    func testChangeSpeakingHostAndRestorePlannerFromMobile() async throws {
        let replacement = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let writer = backend(.codex), original = backend(.claudeCode), substitute = backend(.acp)
        await answer("Draft", using: writer)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await original.enqueueScript([.init(delay: 0, event: .textDelta("Writing final plan")),
            .result(sessionId: "host", sideEffect: { for await _ in gate {} })], forCwd: repo.path)
        await answer("Updated final plan", using: substitute)
        let id = try await state.startCodingPlan(goal: "Plan backups", source: "",
            configuration: .init(planner: planner, hostOverride: host, reviewers: []),
            project: project, worktreePath: nil, worktreeBranch: nil, in: nil)
        let room = try XCTUnwrap(state.codingPlanRoom(for: id))
        try await waitForText("Writing final plan", in: room)
        _ = try await state.performMobileDebate(.updateHost(sessionID: id, host: replacement))
        release.finish()
        await room.task?.value
        XCTAssertEqual(room.plan.contributions.map(\.text), ["Draft", "Updated final plan"])
        XCTAssertEqual(room.plan.contributions.last?.model, replacement)
        state.codingPlanRooms.removeAll()
        let data = try await state.performMobileDebate(.read(sessionID: id, knownRevision: nil))
        let snapshot = try JSONDecoder().decode(DebateSnapshot.self, from: data)
        XCTAssertEqual(snapshot.hostOverride, replacement)
        XCTAssertEqual(snapshot.canEditHost, true)
        _ = try await state.performMobileDebate(.updateHost(sessionID: id, host: nil))
        let saved = try XCTUnwrap(state.threadStore.codingPlan(for: id))
        XCTAssertNil(saved.configuration.hostOverride)
        XCTAssertEqual(saved.configuration.host, planner)
        XCTAssertEqual(saved.contributions.last?.model, replacement)
    }

    func testPairedDebateEditsReadyReviewerAndRestoresSelection() async throws {
        let models = state.codingModelSections.flatMap(\.models)
        let original = try XCTUnwrap(models.first { $0.provider == .acp })
        let replacement = try XCTUnwrap(models.first { $0.provider != .acp })
        let speaker = backend(.acp)
        for response in ["Draft", "Agenda", "Review", "Final plan"] { await answer(response, using: speaker) }
        var reviewer = DebateReviewer(model: original, prompt: "Check backups")
        let id = UUID()
        _ = try await state.performMobileDebate(.create(id: id, projectID: project.id, goal: "Plan storage",
                                                        planner: original, host: nil, reviewers: [reviewer]))
        let room = try XCTUnwrap(state.codingPlanRoom(for: id.uuidString))
        await room.task?.value
        reviewer.model = replacement
        reviewer.prompt = "Check recovery"
        _ = try await state.performMobileDebate(.updateReviewer(sessionID: id.uuidString, reviewer: reviewer))
        state.codingPlanRooms.removeAll()
        let read = try await state.performMobileDebate(.read(sessionID: id.uuidString, knownRevision: nil))
        let snapshot = try JSONDecoder().decode(DebateSnapshot.self, from: read)
        XCTAssertEqual(snapshot.reviewers, [reviewer])
        XCTAssertEqual(snapshot.messages?.first { $0.speaker == "Reviewer 1" }?.model, original.displayName)
        XCTAssertEqual(snapshot.canImplement, true)
    }

    func testMobileReviewShowsUnappliedSuggestionsAsDiff() {
        let review = CodingPlanReview("Looks good.\n```suggestion\nold step\n---\nnew step\n```")
        XCTAssertEqual(AppState.mobileReviewMarkdown(review, applied: [], streaming: false),
                       "Looks good.\n\n**Suggested change**\n```diff\n- old step\n+ new step\n```")
        XCTAssertEqual(AppState.mobileReviewMarkdown(review, applied: review.edits, streaming: false), "Looks good.")
    }

    func testPairedDebateImplementsPlanWithoutChangingDesktopWindow() async throws {
        let model = try XCTUnwrap(state.codingModelSections.flatMap(\.models).first { $0.provider == .acp })
        let speaker = backend(.acp)
        await answer("First draft", using: speaker)
        await answer("Finished plan", using: speaker)
        let decoder = JSONDecoder()
        let created = try await state.performMobileDebate(.create(id: UUID(), projectID: project.id, goal: "Plan backups",
                                                                  planner: model, host: nil, reviewers: []))
        let sessionID = try decoder.decode(SessionSummary.self, from: created).id
        let room = try XCTUnwrap(state.codingPlanRoom(for: sessionID))
        await room.task?.value
        let read = try await state.performMobileDebate(.read(sessionID: sessionID, knownRevision: nil))
        let snapshot = try decoder.decode(DebateSnapshot.self, from: read)
        XCTAssertEqual(snapshot.canImplement, true)
        XCTAssertEqual(snapshot.planner?.key, model.key)
        XCTAssertEqual(snapshot.implementationThreadIDs, [])
        let version = try XCTUnwrap(snapshot.versions?.last)

        let resultID = UUID().uuidString
        await speaker.enqueueScript([.systemInit(sessionId: resultID), .assistantText("Implemented"), .result(sessionId: resultID)],
                                    forCwd: repo.path)
        let reply = try await state.performMobileDebate(.implement(sessionID: sessionID, versionID: version.id,
                                                                   model: model, effort: nil))
        let implementation = try decoder.decode(SessionSummary.self, from: reply)
        XCTAssertNotEqual(implementation.id, sessionID)
        XCTAssertEqual(implementation.projectId, project.id)
        XCTAssertNil(window.currentSessionId)
        XCTAssertEqual(state.threadStore.codingPlan(for: sessionID)?.approvedVersionID, version.id)
        let after = try await state.performMobileDebate(.read(sessionID: sessionID, knownRevision: nil))
        let approved = try decoder.decode(DebateSnapshot.self, from: after)
        XCTAssertTrue(approved.approved)
        XCTAssertEqual(approved.implementationThreadIDs?.count, 1)
    }
}

extension CodingPlanTests {
    func testReviewerImageSurvivesReconciliationStorageAndMobileRead() async throws {
        let room = try savedDesignRoom(markdown: "Show a library.")
        let planID = room.plan.id
        defer { try? FileManager.default.removeItem(at: CodingPlanImages.directory(for: planID)) }
        _ = room.plan.addReviewer(.init(model: reviewer, prompt: "Illustrate the library."))
        let source = try XCTUnwrap(NSImage(systemSymbolName: "books.vertical", accessibilityDescription: nil)?.tiffRepresentation)
        let input = repo.appending(path: "books.tiff")
        try source.write(to: input)
        let review = """
        > Show the layout.

        ```suggestion
        Show a library.
        ---
        Show a library.

        ![Library with book covers](generate-image)
        ```
        """
        let resolved = try await CodingPlanImages.resolve(review) { description in
            XCTAssertEqual(description, "Library with book covers")
            return try await CodingPlanImages.save(path: input.path, planID: planID)
        }
        room.plan.finish(.review(0), text: resolved)
        let proposal = try XCTUnwrap(room.plan.versions.last?.markdown)
        let image = try XCTUnwrap(PlanImageReference.images(in: proposal, planID: planID).first)
        XCTAssertTrue(PlanImageReference.images(in: proposal, planID: UUID()).isEmpty)
        let final = try await CodingPlanImages.resolve(proposal) { _ in
            XCTFail("The host must reuse the reviewer's illustration")
            throw CancellationError()
        }
        room.plan.finish(.reconcile, text: final)
        try state.threadStore.saveCodingPlan(room.plan)
        XCTAssertEqual(state.threadStore.codingPlan(for: planID.uuidString)?.versions.last?.markdown, proposal)
        let result = try await state.performMobileDebate(.image(sessionID: planID.uuidString, imageID: image.id))
        let data = try JSONDecoder().decode(Data.self, from: result)
        XCTAssertNotNil(NSImage(data: data))
        let pdf = try MarkdownPDF.data(for: final, images: [image.url: data])
        let page = try XCTUnwrap(PDFDocument(data: pdf)?.page(at: 0)?.pageRef)
        var resources: CGPDFDictionaryRef?
        var objects: CGPDFDictionaryRef?
        let dictionary = try XCTUnwrap(page.dictionary)
        XCTAssertTrue(CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources))
        let resourceDictionary = try XCTUnwrap(resources)
        XCTAssertTrue(CGPDFDictionaryGetDictionary(resourceDictionary, "XObject", &objects))
    }

    func testHostImageRequestsSkipSamplesAndReuseRepeatedImages() async throws {
        let example = "```markdown\n![Example](generate-image)\n```"
        let request = "![Two library shelves](generate-image)"
        let file = repo.appending(path: "library illustration.jpg")
        var calls = 0
        let response = try await CodingPlanImages.resolve([example, request, request].joined(separator: "\n\n")) { description in
            calls += 1
            XCTAssertEqual(description, "Two library shelves")
            return file
        }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(response.contains(example))
        XCTAssertEqual(response.components(separatedBy: file.absoluteString).count, 3)
    }
}
