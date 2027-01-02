import Foundation
import RuntimeProtocol
import RxAgentCore
import RxCodeRuntimeCore

extension Runtime {
    func persist(_ run: RuntimeRun) throws {
        try JSONEncoder().encode(run).write(
            to: tasks.appendingPathComponent(run.id.uuidString + ".json"), options: .atomic)
        runs[run.id] = run
        agentHistory.save(run)
        if let id = run.conversationID { conversations.update(id, run: run.id) }
    }

    func submit(_ submission: RuntimeSubmission, device: String?, automation: AgentAutomation? = nil,
                assignment: ProjectAssignment? = nil, reportPrompt: String? = nil) throws -> RuntimeRun {
        if let previous = runs.values.first(where: { $0.submission.id == submission.id }) {
            let original = previous.submission
            let assignedRetry = original.conversationID == nil && submission.conversationID == previous.conversationID
            var retry = RuntimeSubmission(id: original.id, workspace: original.workspace, agent: original.agent,
                parent: original.parent, provider: original.provider, model: original.model, prompt: original.prompt,
                taskID: original.taskID, delegatedBy: original.delegatedBy, conversationID: previous.conversationID,
                permissionMode: original.permissionMode)
            retry.agentTools = original.agentTools
            guard original == submission || (assignedRetry && retry == submission) else {
                throw RuntimeFailure("Submission ID already in use")
            }
            return previous
        }
        let setup = try prepareJob(submission, automated: automation != nil)
        var waitingFor: UUID?
        var account = settings(submission.provider).active
        var resume: String?
        let conversationID: UUID
        if let parent = submission.parent {
            guard let last = runs[parent], let id = last.conversationID,
                conversations.turns[id]?.last == parent
            else {
                throw RuntimeFailure("This conversation changed. Refresh before sending again.")
            }
            if last.phase.active {
                // Only a personal chat with an explicit, current conversation can
                // enqueue a successor. Projects and assignments remain single-turn.
                guard last.isPersonalAgentMessage, automation == nil,
                      submission.conversationID == id, submission.canFollow(last.submission),
                      submission.taskID == last.submission.taskID
                else { throw RuntimeFailure("This conversation changed. Refresh before sending again.") }
                waitingFor = parent
            } else {
                try ConversationState.validate(submission, after: last)
            }
            conversationID = id
            if submission.provider == last.submission.provider {
                account = last.account
                resume = last.session?.isEmpty == false ? last.session : nil
            }
        } else {
            conversationID = submission.conversationID ?? UUID()
            guard conversations.turns[conversationID] == nil, runs[conversationID] == nil else {
                throw RuntimeFailure("This conversation already exists. Refresh before sending again.")
            }
        }
        var run = RuntimeRun(submission: submission)
        run.conversationID = conversationID
        run.assignmentID = assignment?.id
        run.assignmentOwner = assignment?.owner
        run.isAssignmentReport = reportPrompt == nil ? nil : true
        run.automationID = automation?.id
        run.trigger = automation?.trigger
        run.account = account
        try persist(run)
        if let waitingFor {
            followUps[waitingFor] = (id: run.id, device: device)
            return run
        }
        try startJob(run, device: device, setup: setup, resume: resume, reportPrompt: reportPrompt)
        return runs[run.id] ?? run
    }

    typealias JobSetup = (executable: URL, directory: URL, instructions: String)

    func prepareJob(_ submission: RuntimeSubmission, automated: Bool) throws -> JobSetup {
        guard
            !removing(submission.provider), let executable = executable(submission.provider)
        else {
            throw RuntimeFailure("Install \(submission.provider.name) on this runtime first")
        }
        guard !submission.prompt.isEmpty, submission.prompt.utf8.count < 128_000,
            submission.model.map({ !$0.hasPrefix("-") && $0.count <= 256 }) ?? true
        else {
            throw RuntimeFailure("Invalid prompt or model")
        }
        let profile = submission.agent.flatMap { state.agents[$0] }
        if submission.agent != nil {
            guard profile?.provider == submission.provider, profile?.model == submission.model else {
                throw RuntimeFailure("Agent configuration changed. Reload its profile.")
            }
        }
        let whatsApp = whatsAppRun(submission)
        if whatsApp != nil, !ChatOnly.supports(submission.provider) { throw RuntimeFailure(ChatOnly.unsupported) }
        var readable = profile
        // Others read along in a group, so the agent's notes stay out, including the older ones in its profile.
        let hidesNotes = whatsApp?.chat?.group == true
        if hidesNotes { readable?.memory = nil }
        var instructions = readable?.prompt ?? ""
        if let profile, !hidesNotes { instructions += try memoryInstructions(profile.id) }
        if let owner = submission.delegatedBy {
            guard let delegator = state.agents[owner], let profile, profile.id != owner,
                submission.taskID == nil, !automated,
                !submission.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw RuntimeFailure("Choose a different agent and provide an assignment.") }
            // Only the helper's profile and memory are part of the assignment.
            instructions += "\nYou are working as a subagent for \(delegator.name)."
        }
        let directory: URL
        if let workspace = submission.workspace {
            directory = try folder(workspace)
        } else if let profile {
            let home = root.appendingPathComponent("agents", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let exists = FileManager.default.fileExists(
                atPath: home.appendingPathComponent(profile.id.uuidString).path)
            directory = try Workspace.folder(profile.id.uuidString, under: home, create: !exists)
        } else {
            throw RuntimeFailure("Choose a workspace or personal agent")
        }
        return (executable, directory, instructions)
    }

    private func startFollowUp(after parent: RuntimeRun, id: UUID, device: String?) {
        guard let run = runs[id], run.phase == .accepted, processes[id] == nil else { return }
        do {
            let session = parent.session?.isEmpty == false ? parent.session : nil
            guard parent.phase == .completed, session != nil || parent.isVoiceCall || parent.needsAgentChatRecovery,
                  parent.account == run.account, parent.conversationID == run.conversationID else {
                throw RuntimeFailure("The previous message did not finish with a resumable session.")
            }
            guard !paused else { throw RuntimeFailure("Maintenance in progress") }
            try authorize(.submit(run.submission), device: device)
            try ConversationState.validate(run.submission, after: parent)
            let setup = try prepareJob(run.submission, automated: false)
            try startJob(run, device: device, setup: setup, resume: session)
        } catch {
            try? finish(id, phase: .failed, failure: (error as? RuntimeFailure)?.message ?? "Could not start this follow-up.")
        }
    }

    func startJob(
        _ accepted: RuntimeRun, device: String?, setup: JobSetup, resume: String?, offer: RuntimeCallOffer? = nil,
        reportPrompt: String? = nil
    ) throws {
        let run = accepted
        let (executable, directory, instructions) = setup
        let submission = run.submission
        let (provider, account) = client(for: run)
        let whatsApp = whatsAppRun(submission)
        let resources = (state.resources ?? [:]).values.filter {
            $0.enabled && $0.kind == .skill && $0.provider == provider && whatsApp == nil
        }
        let servers = activeServers(for: provider).filter {
            whatsApp == nil || whatsApp?.chat?.tools.contains($0.id.uuidString.lowercased()) == true
        }
        // Agents see the paths of their container, and only the programs they need.
        let client = program(executable)
        var programs = [client.mount]
        if isolation.enabled {
            for server in servers {
                programs += Self.contained(server).1.filter { !programs.contains($0) }
            }
        }
        let bridge = offer == nil && whatsApp == nil ? terminalBridge(for: run) : nil
        if let bridge {
            programs += bridge.mounts
        }
        let memoryTools = memoryBridge(for: run, servers: servers, device: device)
        let usesComputer = whatsApp?.chat?.computerTools.isEmpty == false
        let hasOwnTools = run.usesChatTools || run.assignmentID != nil || (run.isWrittenAgentChat && serviceAdapter != nil)
        if (!servers.isEmpty || usesComputer || (hasOwnTools && whatsApp == nil)) && memoryTools == nil {
            try finish(run.id, phase: .failed, failure: "The built-in rxcode-ide bridge is unavailable. Update the runtime service adapter.")
            return
        }
        if let memoryTools {
            // Docker refuses the same mount twice.
            programs += memoryTools.mounts.filter { !programs.contains($0) }
        }
        let skills: String
        do {
            skills = try skillInstructions(resources, for: run.id, mounts: &programs)
        } catch {
            try finish(run.id, phase: .failed, failure: "Could not prepare the installed skills.")
            return
        }
        let projects = personalProjects(for: run)
        let context = chatContext(for: run, resume: resume)
        let github: ProjectGitHub?
        do {
            github = try githubForJob(submission.workspace, at: directory)
        } catch {
            try finish(run.id, phase: .failed, failure: "Could not prepare GitHub access. Reconnect this project.")
            return
        }
        if let github {
            programs.append(.init(github.client.path))
            if let serviceAdapter { programs.append(.init(serviceAdapter.path)) }
        }
        let chatOnly = servers.isEmpty ? instructions : instructions + RuntimeMCP.instructions
        let process = AgentProcess(
            executable: isolation.enabled ? URL(fileURLWithPath: client.path) : executable, directory: directory, submission: submission,
            instructions: whatsApp != nil ? chatOnly + projects.instructions : instructions + projects.instructions + skills + run.browserInstructions + run.appInstructions
                + (serviceAdapter == nil ? "" : github?.instructions ?? "")
                + (bridge == nil ? "" : ToolBridge.terminalInstructions)
                + (memoryTools == nil || (submission.agent == nil && run.assignmentID == nil) ? "" : ideInstructions(run, device: device))
                + (servers.isEmpty ? "" : RuntimeMCP.instructions)
                + (context == nil ? recentCall(before: run) : ""),
            resume: resume ?? context?.session, reportPrompt: reportPrompt)
        process.priorMessages = context?.messages ?? ""
        process.chatOnly = whatsApp != nil
        process.call = offer.map { .init(offer: $0, history: recentMessages(before: run)) }
        processes[run.id] = process
        do {
            process.environment = try environment(provider, account)
            github?.configure(&process.environment, adapter: serviceAdapter)
            if case .acp = provider {
                process.arguments = arguments(provider)
                process.authenticationMethod = settings(provider).methods[account?.uuidString ?? "default"]
            }
            try process.apply([bridge, memoryTools].compactMap { $0 }, provider: provider)
            // Codex otherwise stops waiting for the user after a minute.
            if let bridge { process.allow(bridge, provider: provider, timeout: 660) }
            if let memoryTools { process.allow(memoryTools, provider: provider, timeout: !servers.isEmpty ? 720 : usesComputer ? ChatOnly.toolTimeout : nil) }
            let id = run.id
            if let github, github.binding?.appGrant != nil, let serviceAdapter {
                githubRenewals[id] = Task {
                    do {
                        var launched = false
                        var warned = false
                        while processes[id] != nil {
                            let delay: TimeInterval
                            do {
                                delay = try await refreshGitHub(github, job: id, adapter: serviceAdapter)
                                warned = false
                            } catch {
                                // A network outage or expired grant must not interrupt unrelated work.
                                guard !Task.isCancelled, var current = runs[id], current.phase.active else { return }
                                if !warned {
                                    current.add(.status, "GitHub access couldn’t renew. If this continues, reconnect in GitHub Access.")
                                    try persist(current)
                                    warned = true
                                }
                                delay = 120
                            }
                            if !launched {
                                try Task.checkCancellation()
                                try authorize(.submit(submission), device: device)
                                try launchPrepared(id, device: device, programs: programs, projects: projects.mounts)
                                launched = true
                            }
                            try await Task.sleep(for: .seconds(delay))
                        }
                    } catch {
                        guard !Task.isCancelled, processes[id] != nil else { return }
                        try? finish(id, phase: .failed, failure: "Could not start this project run. Check runtime access.")
                    }
                }
            } else {
                try launchPrepared(id, device: device, programs: programs, projects: projects.mounts)
            }
        } catch { try finish(run.id, phase: .failed) }
    }

    private func launchPrepared(_ id: UUID, device: String?, programs: [Container.Mount], projects: [Container.Mount]) throws {
        guard let process = processes[id], var run = runs[id] else { return }
        if isolation.enabled {
            Task { await launch(process, id, device: device, directory: process.directory, programs: programs, projects: projects) }
        } else {
            process.start(runtime: self, run: run, device: device, permissionMode: permissionMode(for: run.submission, device: device))
            run.phase = .running
            try persist(run)
        }
    }

    /// Evaluate the submitting device's access at launch, including after an image download.
    func permissionMode(for submission: RuntimeSubmission, device: String?) -> PermissionMode {
        if submission.permissionMode == .ask { return .default }
        if let device, state.devices[device]?.contains(.approve) != true { return .default }
        return .auto
    }

    /// Starts an accepted run in its own container. The first one can wait for a download,
    /// so this doesn't hold up the reply to the device.
    private func launch(
        _ process: AgentProcess, _ id: UUID, device: String?, directory: URL, programs: [Container.Mount],
        projects: [Container.Mount]
    ) async {
        do {
            let engine = try await engine {
                guard var run = runs[id], run.phase.active else { return }
                run.add(.tool, "Download Docker image " + isolation.image)
                try? persist(run)
            }
            // It can be interrupted while Docker gets ready.
            guard processes[id] === process, var run = runs[id] else { return }
            let submission = run.submission
            if run.isPersonalAgentMessage {
                try authorize(.submit(submission), device: device)
                // An image pull can outlive a permission change or folder replacement.
                for mount in projects {
                    let name = URL(fileURLWithPath: mount.source).lastPathComponent
                    guard state.folders.values.contains(name),
                          try Workspace.folder(name, under: workspaces, create: false).path == mount.source
                    else { throw RuntimeFailure("Project is no longer available.") }
                }
            }
            if run.isPersonalAgentMessage, submission.parent != nil {
                guard !paused, let agent = submission.agent.flatMap({ state.agents[$0] }),
                      agent.provider == submission.provider, agent.model == submission.model else {
                    throw RuntimeFailure("Agent configuration changed. Reload its profile.")
                }
            }
            let (provider, account) = client(for: run)
            let container = try container(
                engine, id: id, provider: provider, account: account, directory: directory,
                key: (submission.workspace ?? submission.agent ?? id).uuidString, workspace: submission.workspace,
                programs: programs + projects)
            process.enter(container)
            process.start(runtime: self, run: run, device: device, permissionMode: permissionMode(for: submission, device: device))
            run.phase = .running
            try persist(run)
        } catch {
            guard processes[id] === process else { return }
            try? finish(
                id, phase: .failed,
                failure: (error as? RuntimeFailure)?.message ?? "Could not start the agent's Docker container.")
        }
    }

    func recoverRejectedResume(_ id: UUID, device: String?) -> Bool {
        guard !paused, let run = runs[id], run.isPersonalAgentMessage, !run.isVoiceCall, run.phase == .running,
              run.session == nil, run.agentReadAt == nil, run.pending == nil,
              run.events.allSatisfy({ $0.kind == .tool && $0.tool == nil }),
              let process = processes[id], process.resume != nil,
              let agent = run.submission.agent.flatMap({ state.agents[$0] }),
              agent.provider == run.submission.provider, agent.model == run.submission.model,
              (try? authorize(.submit(run.submission), device: device)) != nil else { return false }
        let history = historyPrompt(before: run)
        process.restart(runtime: self, run: run, device: device, mode: permissionMode(for: run.submission, device: device),
                        history: history)
        return true
    }

    func receive(_ event: AgentEvent, for id: UUID) {
        guard var run = runs[id], let process = processes[id], run.phase.active else { return }
        do {
            let tool: RuntimeToolEvent?
            switch event {
            case .sessionStarted(let info):
                run.session = info.nativeSessionID
                tool = nil
            case .userInputAccepted, .thinkingDelta:
                // Record the acknowledgement once without journaling private reasoning.
                guard run.markAgentRead() else { return }
                tool = nil
            case .textDelta(let text):
                if run.usesChatTools {
                    guard run.markAgentRead() else { return }
                } else {
                    run.markAgentRead()
                    run.add(.text, text)
                }
                tool = nil
            case .toolCallStarted(let key, let name):
                run.markAgentRead()
                tool = process.toolEvents.start(id: key, name: name)
            case .toolCallInput(let key, let input):
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                tool = process.toolEvents.input(id: key, json: try encoder.encode(input))
            case .toolCallResult(let key, let output, let failed):
                tool = process.toolEvents.result(id: key, output: output, failed: failed)
            case .turnEnded(let result):
                guard !result.isBackgroundFollowUp else { return }
                if run.session == nil, let session = result.nativeSessionID {
                    run.session = session
                    try persist(run)
                }
                try finish(id, phase: result.isError ? .failed : .completed)
                return
            case .failed(let error):
                // Raw provider errors and stderr can contain account credentials.
                if case .protocolViolation(let message) = error,
                   message.hasPrefix(run.submission.provider.name + " does not support "),
                   message.contains(" MCP. Disable ") {
                    try finish(id, phase: .failed, failure: message)
                } else {
                    exited(id)
                }
                return
            default: return
            }
            if let tool {
                run.events.append(.init(id: run.events.count + 1, kind: .tool, text: tool.name, tool: tool))
            }
            try persist(run)
        } catch { try? finish(id, phase: .failed) }
    }

    func requestApproval(_ id: UUID, detail: String) async -> PermissionDecision {
        guard var run = runs[id], processes[id] != nil, run.phase.active, run.pending == nil,
              !Task.isCancelled else { return .deny }
        let request = RuntimeApproval(detail: detail, expires: .now.addingTimeInterval(600))
        run.markAgentRead()
        run.phase = .waiting
        run.pending = request
        run.add(.status, detail)
        do { try persist(run) } catch {
            try? finish(id, phase: .failed)
            return .deny
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(600))
            try self.decide(id, request.id, allow: false, expired: true)
        }
        defer { timer.cancel() }
        let allowed = await withTaskCancellationHandler {
            await withCheckedContinuation { decisions[id] = $0 }
        } onCancel: {
            Task { try? await self.decide(id, request.id, allow: false) }
        }
        return allowed ? .allow : .deny
    }

    func decide(_ id: UUID, _ approval: UUID, allow: Bool, expired: Bool = false) throws {
        guard var run = runs[id], let request = run.pending, request.id == approval,
            processes[id] != nil, let decision = decisions[id], expired || request.expires > Date()
        else {
            throw RuntimeFailure("Approval expired or already answered")
        }
        run.phase = .running
        run.pending = nil
        run.add(.decision, expired ? "Timed out" : allow ? "Allowed once" : "Denied")
        try persist(run)
        decisions[id] = nil
        decision.resume(returning: allow && !expired)
    }

    func exited(_ id: UUID) {
        guard let run = runs[id], run.phase.active else { return }
        let image = run.session == nil ? processes[id]?.container?.engine.image : nil
        try? finish(
            id, phase: .failed,
            failure: image.map {
                "The agent stopped before it started a session. Check that it is signed in, and that the Docker image \($0) includes Git and Node.js."
            })
    }

    func finish(_ id: UUID, phase: RuntimeRun.Phase, failure: String? = nil) throws {
        githubRenewals.removeValue(forKey: id)?.cancel()
        processes.removeValue(forKey: id)?.stop()
        closeTerminals(of: id)
        memoryBridges.removeValue(forKey: id)?.stop()
        chatComputers.removeValue(forKey: id)?.close()
        Self.cleanSkills(for: id, under: root)
        decisions.removeValue(forKey: id)?.resume(returning: false)
        guard var run = runs[id], run.phase.active else { return }
        Workspace.removeBrowserFrame(for: run, under: root)
        if phase == .completed { run.markAgentRead() }
        run.phase = phase
        run.pending = nil
        run.failure = failure
        if let parent = run.submission.parent {
            run.recoverPersonalSession(after: runs[parent])
        }
        if let workspace = run.submission.workspace, let dir = try? folder(workspace),
            let changes = try? Workspace.inspect(dir, [["status", "--short"]]).first, !changes.isEmpty
        {
            run.add(.changes, changes)
        }
        run.add(.status, failure ?? phase.rawValue)
        try persist(run)
        if let parent = run.submission.parent, followUps[parent]?.id == id {
            followUps[parent] = nil
        }
        if let next = followUps.removeValue(forKey: id) {
            // Dispatch on the next actor turn so a chain of failures cannot recurse.
            Task { self.startFollowUp(after: run, id: next.id, device: next.device) }
        }
        if run.assignmentID == nil && run.isAssignmentReport != true { try enqueueHooks(for: run) }
        if state.assignments?.isEmpty == false { Task { try? self.processAssignments() } }
    }
}

extension RuntimeRun {
    /// A job can fail before the provider starts, for example during Docker setup.
    /// Keep the last session without treating the failed prompt as read or replaying it.
    mutating func recoverPersonalSession(after previous: RuntimeRun?) {
        guard phase == .failed, session == nil, agentReadAt == nil, isPersonalAgentMessage, !isVoiceCall,
              let previous, !previous.phase.active, previous.isPersonalAgentMessage,
              submission.parent == previous.id, conversationID != nil, conversationID == previous.conversationID,
              account == previous.account, submission.canFollow(previous.submission),
              previous.session?.isEmpty == false else { return }
        session = previous.session
    }

    var appInstructions: String {
        guard isPersonalAgentMessage else { return "" }
        return """

        Agent Apps: When asked to create an RxCode app, append it to ./rxcode-apps.json, a JSON array \
        of up to 32 native views. Each entry has a title, presentation "mini_app", app {id: fresh UUID}, \
        and spec {root: "r", elements: {r: {type: "Text", props: {text: "Hello"}}}}. Use Stack with \
        children IDs for groups. For live apps include app.language ("javascript" or "swift"), app.source \
        (function body returning a state patch from input.action, input.inputs and input.state) and optional \
        app.interval (15–86400 seconds). Bind text with {"bind":"key","fallback":"—"} and Button actions \
        with {"type":"invoke","name":"action"}. The user opens Apps and approves code on a Mac or paired \
        phone before the Mac runs it. Never put credentials in the catalog.
        """
    }

    var browserFrameName: String { ".rxcode-browser-\(id.uuidString).jpg" }

    /// Each turn has a fresh host-generated name, even when resuming a provider session.
    var browserInstructions: String {
        guard isPersonalAgentMessage else { return "" }
        return """

        Live Browser: When using an authorized browser for this turn, share non-sensitive viewport updates \
        with paired chat viewers by atomically replacing ./\(browserFrameName) in the working directory \
        after page changes (JPEG, at most 2048 pixels per side and 512 KiB). Remove the file when the \
        tab closes or before entering a private page. Never capture credentials, authentication or private pages.
        """
    }

    @discardableResult
    fileprivate mutating func markAgentRead() -> Bool {
        guard agentReadAt == nil, isPersonalAgentMessage else { return false }
        agentReadAt = .now
        return true
    }

    mutating func add(_ kind: Event.Kind, _ text: String) {
        events.append(.init(id: events.count + 1, kind: kind, text: text))
    }
}
