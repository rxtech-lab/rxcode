import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

extension AgentHookTests {
    func testSubagentModelPreferencesAndPhoneUpdates() async throws {
        let owner = try addAgent("Nova")
        state.workspaceDefaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        state.setConfiguredDefaultTaskAgent(provider: .codex, model: "workspace")
        defer { state.setConfiguredDefaultTaskAgent(provider: nil, model: nil) }
        var agent = try XCTUnwrap(state.agentProfile(id: owner.id))
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Task", prompt: "Work", parentSessionId: owner.session)
        XCTAssertEqual(state.helperConfig(job, agent: agent), .init(provider: .codex, model: "workspace"))
        state.updateState(owner.session) {
            $0.agentProvider = .claudeCode
            $0.model = "sonnet"
        }
        agent.helperFollowsAgent = true
        XCTAssertEqual(state.helperConfig(job, agent: agent).model, "sonnet")
        agent.helperFollowsAgent = false
        agent.helperAgent = .init(provider: .acp, model: "client:model")
        XCTAssertEqual(state.helperConfig(job, agent: agent), agent.helperAgent)
        job.agent = .init(provider: .localAgent, model: "group")
        XCTAssertEqual(state.helperConfig(job, agent: agent), job.agent)

        func update(_ profile: AgentProfile) async throws -> AgentProfile {
            _ = try await state.performPhoneAgentRequest(.init(operation: .updateAgent, agent: profile, agentID: owner.id))
            return try XCTUnwrap(state.agentProfile(id: owner.id))
        }
        let pinned = try await update(agent)
        XCTAssertEqual(pinned.helperAgent, agent.helperAgent)
        agent.helperAgent = nil
        agent.helperFollowsAgent = nil
        let legacy = try await update(agent)
        XCTAssertEqual(legacy.helperAgent, pinned.helperAgent)
        agent.helperFollowsAgent = true
        let following = try await update(agent)
        XCTAssertEqual(following.helperFollowsAgent, true)
        XCTAssertNil(following.helperAgent)
        agent.helperFollowsAgent = false
        let reset = try await update(agent)
        XCTAssertEqual(reset.helperFollowsAgent, false)
        XCTAssertNil(reset.helperAgent)
    }

    func testSpawnToolUsesWorkspaceModelEvenWithCachedToolArguments() async throws {
        let owner = try addAgent("Nova")
        state.workspaceDefaults = WorkspaceDefaults(workspaceID: UUID().uuidString)
        state.setConfiguredDefaultTaskAgent(provider: .claudeCode, model: "sonnet")
        defer { state.setConfiguredDefaultTaskAgent(provider: nil, model: nil) }
        let worker = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: worker), .assistantText("Done."), .result(sessionId: worker)], forCwd: project.path)
        _ = try await state.handleAgentHubTool(IDEToolRegistry.agentSpawnSubagentTool.name, arguments: .object([
            "prompt": .string("Check the sidebar"), "project_id": .string(project.id.uuidString),
            "provider": .string("claudeCode"), "model": .string("opus")
        ]), sessionKey: owner.session)
        try await waitUntil("helper report") { self.queued(owner.session).count == 1 }
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.model), ["sonnet"])
    }

    func testNewHelperUsesWorkerToolsAndReportsToTheOriginatingConversation() async throws {
        let owner = try addAgent("Nova")
        state.agentProfiles[0].helperFollowsAgent = true
        let worker = UUID().uuidString
        await backend.enqueueScript([.systemInit(sessionId: worker), .assistantText("Sidebar fixed."), .result(sessionId: worker)], forCwd: project.path)
        let job = try state.assignWork(agentId: owner.id, request: .init(title: "Fix sidebar", prompt: "Fix width", projectID: project.id),
                                       parentSessionId: owner.session)
        try await waitUntil("one final report") { self.queued(owner.session).count == 1 }
        let finished = try XCTUnwrap(state.agentJob(id: job.id))
        XCTAssertEqual(finished.status, .succeeded)
        XCTAssertEqual(finished.sessionKey, worker)
        XCTAssertEqual(finished.resultSummary, "Sidebar fixed.")
        XCTAssertEqual(finished.reports.count, 1)
        XCTAssertTrue(queued(owner.session)[0].contains("Sidebar fixed."))
        let requests = await backend.receivedRequests
        XCTAssertEqual(requests.map(\.toolPolicy.role), [.helper])
        XCTAssertEqual(state.agentToolRole(forSession: owner.session), .mainAgent)
        XCTAssertThrowsError(try state.checkToolRole(IDEToolRegistry.agentRunBackgroundTaskTool.name, sessionKey: owner.session))
        XCTAssertEqual(state.agentToolRole(forSession: worker), .direct)
    }

    func testWaitingAssignmentAndOverdueChecksStayWithTheirWorker() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id)
        let originalTurn = state.stateForSession(worker).activeStreamId
        let job = try state.assignWork(agentId: owner.id, request: .init(title: "Fix sidebar", prompt: "Fix width", threadID: worker),
                                       parentSessionId: owner.session)
        try await waitUntil("assignment queued in busy thread") { self.queued(worker) == ["Fix width"] }
        let time = Date.now.addingTimeInterval(-60)
        let first = try state.scheduleCheck(jobID: job.id, at: time, reason: "Build", prompt: "Check result")
        let second = try state.scheduleCheck(jobID: job.id, at: time.addingTimeInterval(1), reason: "Tests", prompt: "Check result")
        for _ in 0..<2 { state.deliverDueChecks([second, first], jobID: job.id) }
        try await waitUntil("coalesced check") { self.queued(worker).count == 2 }
        XCTAssertEqual(state.agentJob(id: job.id)?.deliveries.filter { $0.kind == .check }.map(\.id), [first.id])
        XCTAssertTrue(queued(worker)[1].contains("Tests"))
        XCTAssertEqual(state.assignmentPresentation(try XCTUnwrap(state.agentJob(id: job.id))).phase, .waiting)
        await state.cancelAgentJob(job.id)
        XCTAssertTrue(queued(worker).isEmpty)
        XCTAssertNil(state.nextCheck(forAssignment: job.id))
        XCTAssertEqual(state.stateForSession(worker).activeStreamId, originalTurn)
    }

    func testRestartLeavesUnconfirmedCheckForUserDecision() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id, busy: false)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Check build", prompt: "Check build",
                           status: .running, sessionKey: worker, parentSessionId: owner.session)
        var check = AgentJob.Delivery(kind: .check, text: "Check result")
        check.state = .sending
        job.record(check)
        state.recordAgentJob(job)
        await state.flushAgentHub()
        let saved = await state.agentHubStore.load()
        state.agentJobs = saved.jobs
        await state.recoverAssignments()
        await state.recoverAssignments()
        XCTAssertEqual(state.agentJob(id: job.id)?.unconfirmedDelivery?.id, check.id)
        let requests = await backend.receivedRequests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(queued(worker).isEmpty)
    }

    func testApprovalFallbackAndLateContactProduceOneMessage() async throws {
        let owner = try addAgent("Nova")
        let worker = addConversation(to: project.id)
        let turn = try XCTUnwrap(state.stateForSession(worker).activeStreamId)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Fix sidebar", prompt: "Fix width",
                           status: .running, sessionKey: worker, parentSessionId: owner.session)
        job.record(.init(id: turn, kind: .assignment, text: job.prompt))
        state.recordAgentJob(job)
        state.agentIntakeClock = clock
        XCTAssertTrue(state.assignmentNeedsUser(promptID: "permission", sessionKey: worker, title: "Edit", isQuestion: false))
        XCTAssertEqual(state.assignmentPresentation(try XCTUnwrap(state.agentJob(id: job.id))).phase, .needsApproval)
        clock.advance(by: .seconds(59))
        XCTAssertTrue(state.agentProfile(id: owner.id)!.phoneMessages.isEmpty)
        clock.advance(by: .seconds(1))
        XCTAssertEqual(state.agentProfile(id: owner.id)?.phoneMessages.count, 1)
        XCTAssertNotNil(state.claimAgentContact(sessionKey: owner.session, approvalID: "permission"))
        XCTAssertNotNil(state.agentJob(id: job.id)?.pendingApproval)
        try await waitUntil("approval routed to owner") { !self.queued(owner.session).isEmpty }
    }

    func testSubagentPromptShowsInMainConversationAndReachesMainAgent() async throws {
        let owner = try addAgent("Nova")
        let subagents = try XCTUnwrap(state.agentProfile(id: owner.id)).subagentProjectId
        let helper = addConversation(to: subagents)
        state.queuePermissionRequest(PermissionRequest(
            id: "helper-edit", toolName: "Edit", toolInput: [:], runToken: "token", sessionId: helper
        ))
        let request = try XCTUnwrap(state.mobilePendingRequests["helper-edit"])
        XCTAssertEqual(request.relaySessionId, owner.session)
        XCTAssertTrue(request.isShown(inSession: owner.session))
        XCTAssertTrue(request.isShown(inSession: helper))
        XCTAssertTrue(request.isRelayed(toSession: owner.session))
        XCTAssertEqual(state.helperPromptSourceTitle(forSession: helper), "Chat")
        try await waitUntil("prompt relayed to owner") { !self.queued(owner.session).isEmpty }
        XCTAssertTrue(queued(owner.session)[0].contains("approval_id: helper-edit"))
        XCTAssertTrue(queued(owner.session)[0].contains("thread_id: \(helper)"))
        let link = ThreadDeepLink(sessionID: helper, projectID: subagents)
        XCTAssertTrue(queued(owner.session)[0].contains("thread_url: \(link.url.absoluteString)"))

        // Repeats of the same prompt are told once.
        state.queuePermissionRequest(request)
        try await settle()
        XCTAssertEqual(queued(owner.session).count, 1)

        // The main agent's own prompts already show in its conversation.
        state.queuePermissionRequest(PermissionRequest(
            id: "own-edit", toolName: "Edit", toolInput: [:], runToken: "token", sessionId: owner.session
        ))
        XCTAssertNil(state.mobilePendingRequests["own-edit"]?.relaySessionId)
    }

    func testMainAgentCanRequestAndReceiveNativeConfirmation() async throws {
        let owner = try addAgent("Nova")
        let name = ConfirmationTool.ideName
        let tools = await state.ideAvailableTools(forSession: owner.session)
        XCTAssertEqual(tools.filter { $0.name == name }.count, 1)
        try state.checkToolRole(name, sessionKey: owner.session)

        let call = Task {
            try await self.state.ideHandleToolCall(
                name: name, arguments: ["title": "Continue?"], sessionKey: owner.session
            )
        }
        defer { call.cancel() }
        try await waitUntil("main agent confirmation") { !self.state.agentPrompts.confirmations.isEmpty }
        let prompt = try XCTUnwrap(state.agentConfirmations(forSession: owner.session).first)
        XCTAssertNil(prompt.relaySessionKey)
        state.resolveAgentConfirmation(id: prompt.id, confirmed: false)
        let result = try await call.value
        XCTAssertEqual(result, state.jsonTextResult(ConfirmationTool.result(confirmed: false)))
        XCTAssertTrue(queued(owner.session).isEmpty)
    }

    func testLocalHelperConfirmationReachesMainAgentAndReturnsToHelper() async throws {
        let owner = try addAgent("Nova")
        let helper = addConversation(to: project.id)
        let turn = try XCTUnwrap(state.sessionStates[helper]?.activeStreamId)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Release", prompt: "Check the release",
                           status: .running, sessionKey: helper, parentSessionId: owner.session)
        job.record(.init(id: turn, kind: .assignment, text: job.prompt))
        state.agentJobs.append(job)

        let local = await state.inProcessAgentTools(sessionKey: helper, role: .helper)
        let tool = try XCTUnwrap(local.tools.first { $0.name == ConfirmationTool.ideName })
        let call = Task { try await local.call(tool.name, ["title": "Publish release?"]) }
        defer { call.cancel() }
        try await waitUntil("helper confirmation in main chat") { !self.queued(owner.session).isEmpty }
        let prompt = try XCTUnwrap(state.agentConfirmations(forSession: owner.session).first)
        XCTAssertEqual(prompt.sessionKey, helper)
        XCTAssertEqual(state.agentConfirmations(forSession: helper).first?.id, prompt.id)
        XCTAssertTrue(try XCTUnwrap(queued(owner.session).first).contains("approval_id: \(prompt.id.uuidString)"))
        state.resolveAgentConfirmation(id: prompt.id, confirmed: true)
        let result = try await call.value
        XCTAssertEqual(result, state.jsonTextResult(ConfirmationTool.result(confirmed: true)))
        XCTAssertNil(state.agentJob(id: job.id)?.pendingApproval)
        XCTAssertTrue(state.agentPrompts.confirmations.isEmpty)
    }

    func testSubagentMobilePromptsUseTheMainConversationAndKeepOriginalDecisions() async throws {
        let owner = try addAgent("Nova")
        let helper = addConversation(to: try XCTUnwrap(state.agentProfile(id: owner.id)).subagentProjectId)
        let source = SubagentPromptSource(sessionID: helper, title: "Chat")
        let edit = PermissionRequest(id: "helper-edit", toolName: "Edit", toolInput: [:], runToken: "token", sessionId: helper)
        let question = PermissionRequest(id: "helper-question", toolName: "AskUserQuestion", toolInput: [:],
                                         runToken: "token", sessionId: helper)
        state.queuePermissionRequest(edit)
        state.queuePermissionRequest(question)
        let confirmation = Task {
            await self.state.requestAgentConfirmation(.init(title: "Continue?"), sessionKey: helper)
        }
        defer { confirmation.cancel() }
        try await waitUntil("helper confirmation") { !self.state.agentPrompts.confirmations.isEmpty }

        let prompts = state.mobilePendingConfirmationPayloads()
        XCTAssertEqual(prompts.count, 2)
        XCTAssertTrue(prompts.allSatisfy { $0.sessionID == owner.session && $0.projectID == owner.id && $0.subagent == source })
        XCTAssertEqual(prompts.first { $0.permission != nil }?.id, edit.promptID.uuidString)
        let questions = state.mobilePendingQuestionPayloads()
        XCTAssertEqual(questions.map(\.toolUseID), [question.id])
        XCTAssertEqual(questions.first?.sessionID, owner.session)
        XCTAssertEqual(questions.first?.subagent, source)
        XCTAssertEqual(state.mobilePendingRequests[question.id]?.sessionId, helper)
        XCTAssertEqual(state.mobileAttentionKind(forSessionId: owner.session), .question)

        await state.handleMobileQuestionAnswer(.init(toolUseID: question.id, answers: []))
        XCTAssertTrue(state.mobilePendingQuestionPayloads().isEmpty)
        await state.handleMobileConfirmationDecision(id: edit.promptID, confirmed: false)
        XCTAssertEqual(state.mobileAttentionKind(forSessionId: owner.session), .permission)
        let id = try XCTUnwrap(prompts.first { $0.permission == nil }.flatMap { UUID(uuidString: $0.id) })
        await state.handleMobileConfirmationDecision(id: id, confirmed: true)
        let confirmed = await confirmation.value
        XCTAssertTrue(confirmed)
        XCTAssertTrue(state.mobilePendingConfirmationPayloads().isEmpty)
        XCTAssertNil(state.mobileAttentionKind(forSessionId: owner.session))
        XCTAssertNil(state.mobileAttentionKind(forSessionId: helper))
    }

    func testApprovalWaitPausesOnlyTheRequestingWatchdogAndSurvivesPromotion() async throws {
        let approvals = [AgentHookDefinition.approvalRequested.name]
        let owner = try addAgent("Nova", hooks: approvals)
        let watcher = try addAgent("Watcher", hooks: approvals)
        let worker = addConversation(to: project.id)
        let window = WindowState()
        window.currentSessionId = owner.session
        state.registerLiveWindow(window)
        let turn = try XCTUnwrap(state.sessionStates[worker]?.activeStreamId)
        var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Tests", prompt: "Run tests",
                           status: .running, sessionKey: worker, parentSessionId: owner.session)
        job.projectGroupID = UUID()
        job.record(.init(id: turn, kind: .assignment, text: job.prompt))
        state.agentJobs.append(job)
        let now = SuspendingClock.now
        state.updateState(worker) {
            $0.lastStreamEventAt = now - .seconds(1040)
            $0.replyEndedAt = now - .seconds(1040)
        }
        let request = PermissionRequest(id: "run", toolName: "Bash", toolInput: [:], runToken: "token", sessionId: worker)
        state.queuePermissionRequest(request)
        XCTAssertEqual(state.projectAttention(projectId: owner.id, in: window).permissions, 1)
        try await waitUntil("group approval forwarded to the agent") { !self.queued(owner.session).isEmpty }
        XCTAssertTrue(try XCTUnwrap(queued(owner.session).first).contains("approval_id: run"))
        XCTAssertTrue(try XCTUnwrap(state.agentJob(id: job.id)).reports.isEmpty)
        try await waitUntil("ordinary approval event") { !self.state.agentHookCenter.waitingEvents(for: watcher.id).isEmpty }
        XCTAssertTrue(state.agentHookCenter.waitingEvents(for: owner.id).isEmpty)
        XCTAssertTrue(state.refreshWatchdogForPendingDecision(sessionID: worker, now: now))
        XCTAssertFalse(state.refreshWatchdogForPendingDecision(sessionID: owner.session, now: now))
        state.sessionIdRedirect[owner.session] = "promoted"
        XCTAssertTrue(try XCTUnwrap(window.pendingPermissions.first).isRelayed(toSession: "promoted"))
        state.clearResolvedPermissionRequests([request])
        XCTAssertTrue(window.pendingPermissions.isEmpty)
        XCTAssertFalse(state.refreshWatchdogForPendingDecision(sessionID: worker, now: now))
        let resumed = state.stateForSession(worker)
        XCTAssertFalse(AppState.isStalledAfterReply(resumed, provider: .claudeCode, now: now))
        XCTAssertNil(AppState.timedOutSilence(resumed, now: now + .seconds(1)))
        XCTAssertNotNil(AppState.timedOutSilence(resumed, now: now + .seconds(600)))
    }

    func testHelperViewsAreAvailableInMainChatAndRetainTheirSource() async throws {
        let owner = try addAgent("Nova")
        let helper = addConversation(to: try XCTUnwrap(state.agentProfile(id: owner.id)).subagentProjectId)
        let other = try addAgent("Other")
        for presentation in ["dialog", "inline"] {
            _ = try await state.handleShowUI(arguments: .object([
                "presentation": .string(presentation),
                "spec": .object(["root": .string("text"), "elements": .object([
                    "text": .object(["type": .string("Text"), "props": .object(["text": .string("Hello")])])
                ])])
            ]), sessionKey: helper)
            let shown = try XCTUnwrap(state.agentPrompts.dialogs.first)
            XCTAssertEqual(shown.sessionKey, helper)
            XCTAssertEqual(shown.relaySessionKey, owner.session)
            XCTAssertEqual(shown.inlineAtSource, presentation == "inline")
            state.dismissAgentUIDialog(id: shown.id)
            XCTAssertEqual(state.agentUIViews(forSession: owner.session).last?.id, shown.id)
            XCTAssertTrue(state.agentUIViews(forSession: other.session).isEmpty)
        }
    }

    func testOldPromptsDoNotDisableTimeoutOnALaterTurn() async throws {
        let session = addConversation(to: project.id)
        let confirmation = Task {
            await self.state.requestAgentConfirmation(.init(title: "Confirm"), sessionKey: session)
        }
        defer { confirmation.cancel() }
        try await waitUntil("confirmation") { !self.state.agentPrompts.confirmations.isEmpty }
        let id = try XCTUnwrap(state.agentPrompts.confirmations.first?.id)
        state.setAgentConfirmationMinimized(id: id, minimized: true)
        XCTAssertTrue(state.refreshWatchdogForPendingDecision(sessionID: session, now: .now))
        let question = PermissionRequest(id: "ask", toolName: "AskUserQuestion", toolInput: [:],
                                         runToken: "token", sessionId: session)
        state.queuePermissionRequest(question)
        state.updateState(session) { $0.activeStreamId = UUID() }
        state.queuePermissionRequest(question)
        XCTAssertFalse(state.refreshWatchdogForPendingDecision(sessionID: session, now: .now))
        state.clearResolvedPermissionRequests([question])
        state.resolveAgentConfirmation(id: id, confirmed: false)
        let answer = await confirmation.value
        XCTAssertFalse(answer)
        try await waitUntil("late reply queued behind the active turn") { self.queued(session).count == 1 }
        XCTAssertTrue(try XCTUnwrap(queued(session).first).contains("rejected"))
    }

    func testNestedPromptsReachTheOriginAndNeverFollowUnrelatedProjectTurns() async throws {
        let owner = try addAgent("Nova")
        let first = addConversation(to: try XCTUnwrap(state.agentProfile(id: owner.id)).subagentProjectId)
        let second = addConversation(to: project.id)
        for (worker, parent) in [(first, owner.session), (second, first)] {
            let turn = try XCTUnwrap(state.sessionStates[worker]?.activeStreamId)
            var job = AgentJob(agentId: owner.id, kind: .subagent, title: "Worker", prompt: "Task",
                               status: .running, sessionKey: worker, parentSessionId: parent)
            job.record(.init(id: turn, kind: .assignment, text: job.prompt))
            state.agentJobs.append(job)
        }
        XCTAssertEqual(state.helperPromptRelay(forSession: second)?.conversation, owner.session)
        XCTAssertTrue(state.assignmentNeedsUser(promptID: "nested", sessionKey: second, title: "Edit", isQuestion: false))
        try await waitUntil("nested notice in main chat") { !self.queued(owner.session).isEmpty }
        XCTAssertTrue(try XCTUnwrap(queued(owner.session).first).contains("approval_id: nested"))
        XCTAssertTrue(queued(first).isEmpty)
        state.assignmentPromptsResolved(["nested"])
        state.updateState(second) { $0.activeStreamId = UUID() }
        XCTAssertNil(state.helperPromptRelay(forSession: second))
        state.agentJobs[0].parentSessionId = "deleted"
        XCTAssertNil(state.helperPromptRelay(forSession: first, createIfNeeded: true))
    }

    func testOnlyActionablePlansPauseTheWatchdog() async {
        let session = addConversation(to: project.id)
        state.beginToolCall(id: "old", name: "ExitPlanMode", for: session)
        XCTAssertFalse(state.refreshWatchdogForPendingDecision(sessionID: session, now: .now))
        await state.applyToolCallInput(id: "old", input: ["plan": .string("Draft")], for: session)
        XCTAssertTrue(state.refreshWatchdogForPendingDecision(sessionID: session, now: .now))
        state.beginToolCall(id: "new", name: "ExitPlanMode", for: session)
        await state.applyToolCallInput(id: "new", input: ["plan": .string("Revised")], for: session)
        state.updateState(session) { $0.planDecisionSummaries["new"] = "Accepted with Ask" }
        XCTAssertFalse(state.refreshWatchdogForPendingDecision(sessionID: session, now: .now))
    }

    func testRelayedPlanDecisionsStayWithTheirSourceEvenWhenToolIDsMatch() async throws {
        let owner = try addAgent("Nova")
        let projectID = try XCTUnwrap(state.agentProfile(id: owner.id)).subagentProjectId
        let helpers = [addConversation(to: projectID), addConversation(to: projectID)]
        for helper in helpers {
            state.beginToolCall(id: "plan", name: "ExitPlanMode", for: helper)
            await state.applyToolCallInput(id: "plan", input: ["plan": .string("Build and test")], for: helper)
        }
        XCTAssertEqual(Set(state.relayedPlans(forSession: owner.session).map(\.sessionID)), Set(helpers))
        XCTAssertTrue(state.relayedPlans(forSession: "unrelated").isEmpty)
        let plans = try XCTUnwrap(state.mobileConfirmationQueuePayload().relayedPlans)
        XCTAssertEqual(Set(plans.map(\.subagent.sessionID)), Set(helpers))
        XCTAssertTrue(plans.allSatisfy { $0.sessionID == owner.session && $0.markdown == "Build and test" })
        await state.handleMobilePlanDecision(.init(toolUseID: "plan", sessionID: helpers[0], action: .reject))
        XCTAssertEqual(state.relayedPlans(forSession: owner.session).map(\.sessionID), [helpers[1]])
        XCTAssertEqual(state.mobileConfirmationQueuePayload().relayedPlans?.map(\.subagent.sessionID), [helpers[1]])
        XCTAssertEqual(state.sessionStates[helpers[0]]?.planDecisionSummaries["plan"], "Rejected")
        XCTAssertNil(state.sessionStates[owner.session]?.planDecisionSummaries["plan"])
    }

    func testCalendarOnlyCountsCurrentTimedEvents() {
        let now = Date.now
        let event = CalendarBusyEntry(start: now.addingTimeInterval(-60), end: now.addingTimeInterval(60))
        var ignored: [CalendarBusyEntry] = []
        for flag in [\CalendarBusyEntry.isAllDay, \.isMarkedFree, \.isCanceled, \.isDeclined] {
            var entry = event
            entry[keyPath: flag] = true
            ignored.append(entry)
        }
        XCTAssertEqual(CalendarBusyEntry.availability(of: ignored, at: now), .free)
        let next = CalendarBusyEntry(start: event.end, end: event.end.addingTimeInterval(60))
        XCTAssertEqual(CalendarBusyEntry.availability(of: [next, event], at: now), .busy(until: next.end))
    }

    func testUnchangedStatusUpdatesAreSuppressed() {
        var job = AgentJob(agentId: UUID(), kind: .subagent, title: "CI", prompt: "Watch CI")
        let first = AgentJob.Report(kind: .update, text: "Still building...")
        let duplicate = AgentJob.Report(kind: .update, text: "  Still building...  ")
        let changed = AgentJob.Report(kind: .update, text: "Tests running...")

        XCTAssertTrue(job.record(first))
        XCTAssertFalse(job.record(duplicate))
        XCTAssertTrue(job.record(changed))
        XCTAssertEqual(job.reports.count, 2)
    }

    func testReportReusesSavedIDAndDeduplicatesSavedVisibleReply() async throws {
        let agent = try addAgent("Bello", busy: false)
        var job = AgentJob(
            agentId: agent.id,
            kind: .subagent,
            title: "Build",
            prompt: "Run build",
            status: .succeeded,
            parentSessionId: agent.session,
            resultSummary: "All 42 tests passed."
        )
        let report = AgentJob.Report(kind: .result, text: "All 42 tests passed.")
        job.record(report)
        state.agentJobs.append(job)

        // Simulate a crash after the visible reply was already saved with the deterministic reply ID.
        state.updateState(agent.session) {
            $0.messages.append(ChatMessage(id: report.replyMessageID, role: .assistant, content: "Build passed!"))
        }

        await state.reportAgentJob(job)

        let updated = try XCTUnwrap(state.agentJob(id: job.id))
        let updatedReport = try XCTUnwrap(updated.reports.first { $0.id == report.id })
        XCTAssertTrue(updatedReport.isAccepted)
        XCTAssertTrue(updatedReport.isReplySaved)
        XCTAssertTrue(updatedReport.isDelivered)
        XCTAssertEqual(updated.reports.count, 1, "Must reuse the saved report instead of creating a new one")
        let sentCount = await backend.receivedRequests.count
        XCTAssertEqual(sentCount, 0, "Must not resend once visible reply with deterministic ID exists")
    }

    func testAcceptedReportStaysPendingUntilReplyIsSaved() async throws {
        let agent = try addAgent("Bello", busy: true)
        let worker = addConversation(to: project.id, busy: false)
        var job = AgentJob(
            agentId: agent.id,
            kind: .subagent,
            title: "Build",
            prompt: "Run build",
            status: .succeeded,
            sessionKey: worker,
            parentSessionId: agent.session,
            resultSummary: "Passed"
        )
        let report = AgentJob.Report(kind: .result, text: "Passed")
        job.record(report)
        state.agentJobs.append(job)

        // Busy thread queues the report: accepted == true, replySaved == false.
        await state.deliverReport(report.id, jobID: job.id)
        let afterQueue = try XCTUnwrap(state.agentJob(id: job.id)?.reports.first { $0.id == report.id })
        XCTAssertTrue(afterQueue.isAccepted)
        XCTAssertFalse(afterQueue.isReplySaved)
        XCTAssertTrue(afterQueue.isPendingDelivery)

        // When the turn later completes and saves the visible reply, settleReportTurn marks replySaved == true.
        state.updateState(agent.session) {
            $0.activeStreamId = report.id
            $0.lastTurnError = nil
            $0.messages.append(ChatMessage(id: report.replyMessageID, role: .assistant, content: "Build passed.", isStreaming: true))
        }
        state.finalizeStreamSession(for: agent.session)
        let link = ThreadDeepLink(sessionID: worker, projectID: project.id)
        XCTAssertTrue(state.stateForSession(agent.session).messages.contains {
            $0.id == report.replyMessageID && $0.content.contains("](\(link.url.absoluteString))")
        })
        state.settleReportTurn(report.id, sessionKey: agent.session)
        let afterSave = try XCTUnwrap(state.agentJob(id: job.id)?.reports.first { $0.id == report.id })
        XCTAssertTrue(afterSave.isReplySaved)
        XCTAssertFalse(afterSave.isPendingDelivery)
    }

    func testDeletedOriginatingThreadClosesDeliveryWithoutLeakingToAnotherConversation() async throws {
        let agent = try addAgent("Bello", busy: false)
        let otherSession = addConversation(to: agent.id, busy: false)

        // Delete the originating thread from summaries, store, and state.
        state.allSessionSummaries.removeAll { $0.id == agent.session }
        state.threadStore.delete(id: agent.session)
        state.sessionStates.removeValue(forKey: agent.session)

        var job = AgentJob(
            agentId: agent.id,
            kind: .subagent,
            title: "Audit",
            prompt: "Audit repo",
            status: .succeeded,
            parentSessionId: agent.session,
            resultSummary: "Audit complete"
        )
        let report = AgentJob.Report(kind: .result, text: "Audit complete")
        job.record(report)
        state.agentJobs.append(job)

        XCTAssertEqual(
            state.resolveAgentNoticeDestination(agent.id, preferred: agent.session),
            .deletedOrigin
        )

        await state.deliverReport(report.id, jobID: job.id)

        let updated = try XCTUnwrap(state.agentJob(id: job.id))
        let updatedReport = try XCTUnwrap(updated.reports.first { $0.id == report.id })
        XCTAssertTrue(updatedReport.isClosed)
        XCTAssertFalse(updatedReport.isPendingDelivery)
        XCTAssertTrue(updated.parentNotified)
        let sentCount = await backend.receivedRequests.count
        XCTAssertEqual(sentCount, 0, "Must never leak reply into a different conversation")
        XCTAssertEqual(state.threadStore.loadQueue(sessionKey: otherSession).count, 0)
    }

    func testCancellationClosesPendingReportsAndIgnoresLateResults() async throws {
        let agent = try addAgent("Bello", busy: false)
        let job = AgentJob(
            agentId: agent.id,
            kind: .subagent,
            title: "Long run",
            prompt: "Run tests",
            status: .running,
            parentSessionId: agent.session
        )
        state.agentJobs.append(job)

        await state.cancelAgentJob(job.id, reason: "User cancelled")
        let cancelled = try XCTUnwrap(state.agentJob(id: job.id))
        XCTAssertEqual(cancelled.status, .cancelled)
        XCTAssertTrue(cancelled.parentNotified)

        // Late result arrives after cancellation — must not reopen or deliver.
        let lateReport = AgentJob.Report(kind: .result, text: "Late completion")
        await state.report(lateReport, jobID: job.id)
        await state.reportAgentJob(cancelled)

        let afterLate = try XCTUnwrap(state.agentJob(id: job.id))
        XCTAssertEqual(afterLate.status, .cancelled)
        XCTAssertTrue(afterLate.reports.isEmpty)
        let sentCount = await backend.receivedRequests.count
        XCTAssertEqual(sentCount, 0)
    }
}
