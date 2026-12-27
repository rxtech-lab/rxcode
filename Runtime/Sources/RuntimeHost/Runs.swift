import Foundation
import RuntimeProtocol

extension Runtime {
    func persist(_ run: RuntimeRun) throws {
        try JSONEncoder().encode(run).write(
            to: tasks.appendingPathComponent(run.id.uuidString + ".json"), options: .atomic)
        runs[run.id] = run
    }

    func submit(_ submission: RuntimeSubmission, automation: AgentAutomation? = nil) throws -> RuntimeRun {
        if let previous = runs.values.first(where: { $0.submission.id == submission.id }) {
            guard previous.submission == submission else {
                throw RuntimeFailure("Submission ID already in use")
            }
            return previous
        }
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
        let config = settings(submission.provider)
        var account = config.active
        var resume: String?
        if let parent = submission.parent {
            guard let last = runs[parent], !last.phase.active,
                last.submission.workspace == submission.workspace,
                last.submission.provider == submission.provider, last.submission.agent == submission.agent,
                let session = last.session, !runs.values.contains(where: { $0.submission.parent == parent })
            else {
                throw RuntimeFailure("This conversation cannot be resumed. Refresh or start a new one.")
            }
            account = last.account
            resume = session
        }
        var run = RuntimeRun(submission: submission)
        run.automationID = automation?.id
        run.trigger = automation?.trigger
        run.account = account
        try persist(run)
        let resources = (state.resources ?? [:]).values.filter {
            $0.enabled && $0.provider == submission.provider
        }
        // Agents see the paths of their container, and only the programs they need.
        let client = program(executable)
        var programs = [client.mount]
        var available = resources
        if isolation.enabled {
            available = resources.map { resource in
                let (contained, mounts) = Self.contained(resource)
                programs += mounts
                return contained
            }
        }
        let skills = resources.filter { $0.kind == .skill }.map {
            "\nSkill: " + $0.name + "\n" + $0.content
        }.joined()
        let process = AgentProcess(
            executable: isolation.enabled ? URL(fileURLWithPath: client.path) : executable, directory: directory, submission: submission,
            instructions: (profile?.prompt ?? "") + skills,
            resume: resume)
        processes[run.id] = process
        do {
            process.process.environment = try environment(submission.provider, account)
            if case .acp = submission.provider {
                process.process.arguments = arguments(submission.provider)
                process.authenticationMethod = config.methods[account?.uuidString ?? "default"]
            }
            try process.apply(available, provider: submission.provider)
            if isolation.enabled {
                Task { await launch(process, run.id, directory: directory, programs: programs) }
            } else {
                try process.start(runtime: self, id: run.id)
                run.phase = .running
                try persist(run)
            }
        } catch { try finish(run.id, phase: .failed) }
        return runs[run.id] ?? run
    }

    /// Starts an accepted run in its own container. The first one can wait for a download,
    /// so this doesn't hold up the reply to the device.
    private func launch(
        _ process: AgentProcess, _ id: UUID, directory: URL, programs: [Container.Mount]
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
            let container = try container(
                engine, id: id, provider: submission.provider, account: run.account, directory: directory,
                key: (submission.workspace ?? submission.agent ?? id).uuidString, workspace: submission.workspace,
                programs: programs)
            process.enter(container)
            try process.start(runtime: self, id: id)
            run.phase = .running
            try persist(run)
        } catch {
            guard processes[id] === process else { return }
            try? finish(
                id, phase: .failed,
                failure: (error as? RuntimeFailure)?.message ?? "Could not start the agent's Docker container.")
        }
    }

    func receive(_ line: Data, for id: UUID) {
        guard var run = runs[id], let process = processes[id], run.phase.active else { return }
        do {
            guard let output = try process.decode(line) else { return }
            switch output {
            case .end(let ok):
                try finish(id, phase: ok ? .completed : .failed)
                return
            case .session(let key): run.session = key
            case .text(let text): run.add(.text, text)
            case .tool(let text): run.add(.tool, text)
            case .approve(let detail, let yes, let no):
                guard run.pending == nil else {
                    try process.send(no)
                    return
                }
                let request = RuntimeApproval(detail: detail, expires: .now.addingTimeInterval(600))
                run.phase = .waiting
                run.pending = request
                decisions[id] = (yes, no)
                run.add(.status, detail)
                Task {
                    try? await Task.sleep(for: .seconds(600))
                    try? self.decide(id, request.id, allow: false, expired: true)
                }
            }
            try persist(run)
        } catch { try? finish(id, phase: .failed, failure: (error as? RuntimeFailure)?.message) }
    }

    func decide(_ id: UUID, _ approval: UUID, allow: Bool, expired: Bool = false) throws {
        guard var run = runs[id], let request = run.pending, request.id == approval,
            let process = processes[id],
            let responses = decisions[id], expired || request.expires > Date()
        else {
            throw RuntimeFailure("Approval expired or already answered")
        }
        run.phase = .running
        run.pending = nil
        run.add(.decision, expired ? "Timed out" : allow ? "Allowed once" : "Denied")
        try persist(run)
        decisions[id] = nil
        do { try process.send(allow ? responses.0 : responses.1) } catch {
            try finish(id, phase: .interrupted)
            throw error
        }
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
        processes.removeValue(forKey: id)?.stop()
        decisions[id] = nil
        guard var run = runs[id] else { return }
        run.phase = phase
        run.pending = nil
        run.failure = failure
        if let workspace = run.submission.workspace, let dir = try? folder(workspace),
            let changes = try? Workspace.inspect(dir, [["status", "--short"]]).first, !changes.isEmpty
        {
            run.add(.changes, changes)
        }
        run.add(.status, failure ?? phase.rawValue)
        try persist(run)
        try enqueueHooks(for: run)
    }
}

extension RuntimeRun {
    mutating func add(_ kind: Event.Kind, _ text: String) {
        events.append(.init(id: events.count + 1, kind: kind, text: text))
    }
}
