import Foundation
import RuntimeProtocol
import RuntimeTerminals

public actor Runtime {
    struct State: Codable {
        var devices: [String: Set<RuntimePermission>] = [:]
        var schedule: RuntimeSchedule?
        var lastCheck: Date?
        var resources: [UUID: RuntimeResource]?
        var mcpSecrets: [UUID: Data]?
        var previousSkills: [UUID: RuntimeResource]?
        var clients: [String: ClientSettings]?
        /// Nil keeps the default, which is to run jobs in Docker.
        var isolated: Bool?
        var image: String?
        var agents: [UUID: RuntimeAgent] = [:]
        var assignments: [UUID: ProjectAssignment]?
        var whatsApp: WhatsAppRun?
        var automations: [UUID: AutomationState]?
        var folders: [UUID: String] = [:]
        var flowcyProjectIDs: [UUID: String]?
        var setups: [UUID: String] = [:]
        var replay: [UUID: Date] = [:]
    }
    public nonisolated let identity: RuntimeIdentity
    let root: URL
    let workspaces: URL
    let tasks: URL
    let taskBoards: URL
    var state: State
    var runs = [UUID: RuntimeRun]()
    var conversations = ConversationIndex()
    var processes = [UUID: AgentProcess]()
    var githubRenewals = [UUID: Task<Void, Never>]()
    /// One successor per active turn. The journal retains each accepted message,
    /// but restarting interrupts outstanding jobs and drops their dispatch authority.
    var followUps = [UUID: (id: UUID, device: String?)]()
    var decisions = [UUID: CheckedContinuation<Bool, Never>]()
    var calls = [UUID: VoiceCall]()
    /// How long a call survives without its device. Replaced in tests.
    var callLease: TimeInterval = 45
    let terminals = TerminalStore()
    var terminalBridges = [UUID: ToolBridge]()
    var mcpRefreshes = [UUID: (connection: UUID?, task: Task<RuntimeMCPCredentials, Error>)]()
    var memoryBridges = [UUID: ToolBridge]()
    var chatComputers = [UUID: ChatComputer]()
    var reportedWhatsAppTools: (agent: UUID, tools: [WhatsAppHost.Tool])?
    let memory: RuntimeMemory
    let agentHistory: AgentChatHistory
    /// The bundled rxcode-service handles terminals and HTTPS downloads.
    let serviceAdapter: URL?
    var shares = [UInt16: Date]()
    var streams = [UUID: PreviewStream]()
    var installation: RuntimeInstallation?
    var logins: [UUID: ProviderLogin] = [:]
    var catalogs: [RuntimeProvider: ModelCatalog] = [:]
    var installing: Bool { installation?.finished == false }
    var cloning = Set<UUID>()
    var docker: RuntimeIsolation.Docker?
    var dockerChecked = Date.distantPast
    var downloads: [String: Task<Bool, Never>] = [:]
    var leftovers: Task<Void, Never>?
    var paused = false
    var invitation: RuntimeInvitation?
    var candidate: String?
    /// The paired device that opened the invitation. Nil for the terminal.
    var inviter: String?
    /// The last confirmed invitation, so a retry after a lost reply succeeds.
    var accepted: UUID?
    private let version: String
    let providerDirectory: URL?

    public init(
        root: URL, version: String = "dev", providerDirectory: URL? = nil, terminalAdapter: URL? = nil
    ) throws {
        self.providerDirectory = providerDirectory
        self.serviceAdapter = terminalAdapter.flatMap {
            FileManager.default.isExecutableFile(atPath: $0.path) ? $0.resolvingSymlinksInPath() : nil
        }
        self.root = root
        memory = RuntimeMemory(root: root)
        agentHistory = AgentChatHistory(root: root.appendingPathComponent("agent-history", isDirectory: true))
        self.version = version
        workspaces = root.appendingPathComponent("workspaces", isDirectory: true)
        tasks = root.appendingPathComponent("tasks", isDirectory: true)
        taskBoards = root.appendingPathComponent("boards", isDirectory: true)
        let files = FileManager.default
        paused = files.fileExists(atPath: root.appendingPathComponent("activating").path)
        for dir in [root, workspaces, tasks, taskBoards] {
            try files.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard
                try files.attributesOfItem(atPath: dir.path)[.type] as? FileAttributeType == .typeDirectory
            else {
                throw RuntimeFailure("Invalid runtime data directory")
            }
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        let key = root.appendingPathComponent("identity")
        if !files.fileExists(atPath: key.path) {
            try RuntimeIdentity().privateBytes.write(to: key, options: .withoutOverwriting)
        }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        identity = try RuntimeIdentity(privateBytes: Data(contentsOf: key))
        let config = root.appendingPathComponent("config.json")
        state =
            files.fileExists(atPath: config.path)
            ? try JSONDecoder().decode(State.self, from: Data(contentsOf: config)) : State()
        for file in try files.contentsOfDirectory(at: tasks, includingPropertiesForKeys: nil)
        where file.pathExtension == "json" {
            var run = try JSONDecoder().decode(RuntimeRun.self, from: Data(contentsOf: file))
            if run.phase.active {
                Self.cleanSkills(for: run.id, under: root)
                ToolBridge.clean(run.id, under: root)
                Workspace.removeBrowserFrame(for: run, under: root)
                run.phase = .interrupted
                run.pending = nil
                run.events.append(
                    .init(
                        id: run.events.count + 1, kind: .status,
                        text: "Runtime restarted. Check changes before resuming."))
                try JSONEncoder().encode(run).write(to: file, options: .atomic)
            }
            runs[run.id] = run
        }
        for thread in RuntimeConversation.group(Array(runs.values)).reversed() {
            // Repair older journals in memory, in order, including consecutive failed launches.
            var previous: RuntimeRun?
            for id in thread.runIDs {
                guard var run = runs[id] else { continue }
                run.conversationID = thread.id
                run.recoverPersonalSession(after: previous)
                agentHistory.save(run, ifMissing: true)
                runs[id] = run
                previous = run
            }
            conversations.record(thread.id, turns: thread.runIDs)
        }
    }

    func commit(_ next: State) throws {
        try JSONEncoder().encode(next).write(
            to: root.appendingPathComponent("config.json"), options: .atomic)
        state = next
        sweep()
    }

    public func invite(direct: URL?, relay: URL?, now: Date = .now) throws -> RuntimeInvitation {
        guard !paused else { throw RuntimeFailure("Maintenance in progress") }
        guard invitation.map({ $0.expires <= now }) ?? true else {
            throw RuntimeFailure("Another invitation is active")
        }
        guard direct != nil || relay != nil else {
            throw RuntimeFailure("Configure a direct address or relay")
        }
        let token = RuntimeInvitation(runtime: identity.id, direct: direct, relay: relay, now: now)
        invitation = token
        candidate = nil
        inviter = nil
        return token
    }

    public func pending(_ id: UUID, now: Date = .now) -> String? {
        guard let invitation, invitation.id == id, invitation.expires > now, let candidate else {
            return nil
        }
        return invitation.confirmation(for: candidate)
    }

    public func confirm(
        _ id: UUID, code: String, permissions: Set<RuntimePermission>, now: Date = .now
    ) throws {
        guard let candidate, pending(id, now: now) == code else {
            throw RuntimeFailure("Confirmation failed")
        }
        var next = state
        next.devices[candidate] = permissions
        try commit(next)
        invitation = nil
        self.candidate = nil
        accepted = id
    }

    /// Only available through the local account's administrative socket.
    public func bootstrap(_ device: String, setup: UUID) throws -> String {
        guard !paused else { throw RuntimeFailure("Maintenance in progress") }
        _ = try identity.seal(RuntimeCommand.status, to: device, request: setup)
        if let existing = state.setups[setup] {
            guard existing == device, state.devices[device] != nil else {
                throw RuntimeFailure("Setup expired")
            }
            return identity.id
        }
        var next = state
        next.setups[setup] = device
        if next.devices[device] == nil { next.devices[device] = Set(RuntimePermission.allCases) }
        try commit(next)
        return identity.id
    }

    public func handle(_ envelope: RuntimeEnvelope, now: Date = .now) async throws -> RuntimeEnvelope {
        try await respond(to: envelope, downloadURL: nil, rangesOnly: false, now: now).envelope
    }

    package func respond(
        to envelope: RuntimeEnvelope, downloadURL: String?, rangesOnly: Bool, now: Date = .now
    ) async throws -> (envelope: RuntimeEnvelope, offerDownload: Bool) {
        if rangesOnly, state.devices[envelope.from] == nil { throw RuntimeFailure("Device is not paired") }
        let request = try identity.open(envelope, as: RuntimeCommand.self, now: now)
        // The temporary public listener cannot pair a device or run any other command.
        if rangesOnly {
            guard case .readRange = request.body else { throw RuntimeFailure("Expected a file range") }
        }
        let device = envelope.from
        var reply = RuntimeReply()
        do {
            if case .join(let id, let proof) = request.body {
                guard let invitation, invitation.id == id, state.devices[device] == nil,
                    candidate == nil || candidate == device,
                    invitation.verify(proof, device: device, now: now)
                else { throw RuntimeFailure("Invalid invitation") }
                candidate = device
                reply.code = invitation.confirmation(for: device)
            } else {
                guard state.devices[device] != nil else { throw RuntimeFailure("Device is not paired") }
                // Submissions are deduplicated durably by submission ID, including a
                // retry of the same envelope over the relay after direct acknowledgement loss.
                // Calls carry their own ID for the same reason.
                switch request.body {
                case .submit, .shareAgentFiles, .call: try authorize(request.body, device: device)
                case _ where request.body.mutates:
                    guard !paused else { throw RuntimeFailure("Maintenance in progress") }
                    var next = state
                    next.replay = next.replay.filter { $0.value > now }
                    guard next.replay[request.id] == nil else {
                        throw RuntimeFailure("Request already processed")
                    }
                    next.replay[request.id] = request.timestamp.addingTimeInterval(90)
                    try commit(next)
                default: break
                }
                reply = try await execute(request.body, device: device)
                if state.devices[device] == nil, case .revoke = request.body {
                    reply = RuntimeReply()
                } else {
                    try authorize(request.body, device: device)
                }
            }
        } catch {
            reply = .init(error: (error as? RuntimeFailure)?.message ?? "Runtime operation failed")
        }
        if let info = reply.fileMetadata, info.size > RuntimeFileMetadata.attachmentLimit {
            reply.fileMetadata?.downloadURL = downloadURL
        }
        return (try identity.seal(reply, to: device, request: request.id, now: now),
                reply.fileMetadata?.downloadURL != nil)
    }

    func authorize(_ command: RuntimeCommand, device: String?) throws {
        guard let device else { return }
        if case .revoke(let key) = command, key == device, state.devices[device] != nil { return }
        guard let access = state.devices[device], access.isSuperset(of: command.permissions) else {
            throw RuntimeFailure("Device lacks permission")
        }
        switch command {
        case .submit(let message):
            if let parent = message.parent, runs[parent]?.isAssignment == true,
               !access.isSuperset(of: RuntimeCapability.subagents.permissions) {
                throw RuntimeFailure("Device lacks permission")
            }
        case .history(let reference, _, _, _):
            let id = runs[reference]?.conversationID ?? reference
            if let head = conversations.turns[id]?.last, runs[head]?.isAssignment == true,
               !access.isSuperset(of: RuntimeCapability.subagents.permissions) {
                throw RuntimeFailure("Device lacks permission")
            }
        case .fetch(let id, _), .interrupt(let id), .decide(let id, _, _):
            if runs[id]?.isAssignment == true, !access.isSuperset(of: RuntimeCapability.subagents.permissions) {
                throw RuntimeFailure("Device lacks permission")
            }
        default: break
        }
    }

    public func execute(_ command: RuntimeCommand, device: String? = nil) async throws -> RuntimeReply {
        try authorize(command, device: device)
        if paused && command.mutates { throw RuntimeFailure("Maintenance in progress") }
        var reply = RuntimeReply()
        var next = state
        switch command {
        case .maintenance:
            reply.schedule = state.schedule ?? RuntimeSchedule()
            reply.managed = canUpdate
            reply.code = try? String(
                contentsOf: root.appendingPathComponent("update-status"), encoding: .utf8)
        case .schedule(let schedule):
            guard schedule.valid && canUpdate else { throw RuntimeFailure("Update schedule unavailable") }
            next.schedule = schedule
            try commit(next)
        case .update: try launchMaintenance("update")
        case .restart: try launchMaintenance("restart-idle")
        case .isolate(let enabled, let image): try isolate(enabled, image: image)
        case .docker(let operation):
            reply.docker = try await DockerInspection.execute(operation, docker: dockerCommand)
            try authorize(command, device: device)
        case .kubernetes(let operation):
            reply.kubernetes = try await KubernetesInspection.execute(operation, providerDirectory: providerDirectory)
            try authorize(command, device: device)
        case .preview(let operation):
            guard let device else { throw RuntimeFailure("Device required") }
            return try preview(operation, device: device)
        case .terminal(let operation):
            reply.terminal = try await terminals.perform(operation)
            try authorize(command, device: device)
        case .agentAttachment(let run, let file, let offset, let count):
            reply.data = try readAttachment(run: run, file: file, offset: offset, count: count)
        case .agentApps(let agent):
            guard state.agents[agent] != nil else { throw RuntimeFailure("Unknown agent") }
            let folder = "agents/\(agent.uuidString)"
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent(folder).path) else { break }
            reply = try await Workspace.transfer(root, path: folder + "/rxcode-apps.json", command: command)
            try authorize(command, device: device)
            guard state.agents[agent] != nil else { throw RuntimeFailure("Unknown agent") }
        case .agentBrowserFrame(let agent, let id, _):
            guard let run = runs[id], run.isPersonalAgentMessage, run.submission.agent == agent,
                  run.phase.active, state.agents[agent] != nil else {
                throw RuntimeFailure("No active personal conversation for this agent.")
            }
            let path = "agents/\(agent.uuidString)/\(run.browserFrameName)"
            reply = try await Workspace.transfer(root, path: path, command: command)
            try authorize(command, device: device)
            if runs[id]?.phase.active != true { return RuntimeReply() }
        case .join: throw RuntimeFailure("Encrypted invitation required")
        case .invite(let action):
            guard let device else { throw RuntimeFailure("Paired device required") }
            reply = try invite(action, from: device)
        case .refreshModels(let provider):
            catalogs[provider]?.expires = .distantPast
            fallthrough
        case .status:
            let info = ProcessInfo.processInfo
            #if arch(arm64)
                let arch = "arm64"
            #else
                let arch = "x86_64"
            #endif
            let disk =
                try? FileManager.default.attributesOfFileSystem(forPath: root.path)[.systemFreeSize]
                as? UInt64
            let linger = info.environment["USER"].map {
                FileManager.default.fileExists(atPath: "/var/lib/systemd/linger/" + $0)
            }
            let clients = installedClients()
            if device != nil && !paused { refreshDocker() }
            let permissions = device.flatMap { state.devices[$0] } ?? Set(RuntimePermission.allCases)
            var features: Set<RuntimeCapability> = [
                .fileRanges, .agentLiveBrowser, .agentInvites, .agentApps,
                .agents, .manageAgents, .agentProfiles, .agentAvatars, .agentArtwork, .deleteAgents, .agentAutomation, .agentMemory, .agentMemoryDatabase, .subagents,
                .projects, .modifyProjects, .taskBoards, .modifyTaskBoards, .conversations, .approvals, .previews,
                .clients, .modelRefresh, .resources, .marketplaceResources, .resourceRevisions, .isolation, .devices, .invites,
            ]
            features.formUnion([.conversationHistory, .agentFollowUps, .agentModelSwitching, .agentChatRecovery,
                                .toolDetails, .skillBundles, .permissionModes, .voiceCalls, .docker, .kubernetes])
            if canUpdate { features.insert(.maintenance) }
            if serviceAdapter != nil { features.formUnion([.whatsApp, .mcpProxy, .agentTerminals, .agentSharedFiles, .agentTools, .githubAccess]) }
            reply.status = .init(
                name: info.hostName, system: info.operatingSystemVersionString, architecture: arch,
                version: version, cores: info.processorCount, memory: info.physicalMemory,
                uptime: info.systemUptime,
                availableDisk: disk, active: runs.values.filter { $0.phase.active }.count,
                pending: decisions.count,
                installed: clients.map(\.id),
                permissions: permissions,
                lingers: linger, installation: installation, clients: permissions.contains(.agents) ? clients : nil,
                models: permissions.contains(.execute)
                    ? modelCatalogs(clients, refresh: device != nil && !paused) : nil,
                isolation: isolation, invites: true, capabilities: features)
            reply.status?.agentAutomation = true
            reply.status?.subagents = true
        case .devices: reply.devices = state.devices
        case .grant(let key, let permissions):
            guard state.devices[key] != nil else { throw RuntimeFailure("Unknown device") }
            next.devices[key] = permissions
            if !permissions.isSuperset(of: RuntimeCapability.agentAutomation.permissions) { next.disableRules(of: key) }
            try commit(next)
            if !permissions.isSuperset(of: RuntimeCapability.subagents.permissions) { try processAssignments(revokedDevice: key) }
        case .revoke(let key):
            next.devices.removeValue(forKey: key)
            next.disableRules(of: key)
            try commit(next)
            try processAssignments(revokedDevice: key)
        case .prepareWhatsApp(let agent): reply.whatsAppHostHash = try prepareWhatsApp(agent)
        case .agents: reply.agents = state.agents.values.sorted { $0.name < $1.name }
        case .agentArtwork(let id, let revision):
            guard state.agents[id]?.avatarRevision == revision else { throw RuntimeFailure("Avatar unavailable") }
            let png = try Data(contentsOf: avatarFile(revision))
            guard RuntimeAvatarArtwork.accepts(png) else { throw RuntimeFailure("Invalid avatar") }
            reply.data = png
        case .resources:
            reply.resources = (state.resources ?? [:]).values.sorted { $0.name < $1.name }
        case .configure(let item): try configure(item)
        case .connectMCP(let item, let credentials, let revision):
            guard serviceAdapter != nil, item.kind == .mcp,
                  try state.resources?[item.id]?.revision() == revision,
                  state.resources?[item.id].map({ $0.kind == .mcp }) ?? true else {
                throw RuntimeFailure("Reload this MCP server before changing its connection.")
            }
            try configure(item, connection: credentials, replacing: true)
            reply.resources = state.resources?[item.id].map { [$0] }
        case .editResource(let id, let replacement, let revision):
            let current = state.resources?[id]
            guard try current?.revision() == revision, current != nil || replacement != nil else {
                throw RuntimeFailure("This resource changed. Reload it before trying again.")
            }
            if let replacement {
                guard replacement.id == id, current == nil || (current?.kind == replacement.kind
                    && current?.provider == replacement.provider && current?.name == replacement.name)
                else { throw RuntimeFailure("Choose the same resource and coding client.") }
                try configure(replacement)
                reply.resources = state.resources?[id].map { [$0] }
            } else {
                next.previousSkills?[id] = nil
                next.resources?[id] = nil
                next.mcpSecrets?[id] = nil
                try commit(next)
            }
        case .rollbackSkill(let id, let revision):
            guard let current = state.resources?[id], current.kind == .skill,
                  try current.revision() == revision, let previous = state.previousSkills?[id],
                  try previous.revision() == current.previousSkillRevision else {
                throw RuntimeFailure("This skill has changed or has no previous version.")
            }
            try configure(previous)
            reply.resources = state.resources?[id].map { [$0] }
        case .removeResource(let id):
            next.previousSkills?[id] = nil
            next.resources?[id] = nil
            next.mcpSecrets?[id] = nil
            try commit(next)
        case .login(let operation):
            guard let device else { throw RuntimeFailure("Paired device required") }
            reply.login = try login(operation, device: device)
        case .account(let provider, let action): try account(provider, action)
        case .installRegistry(let provider, let version):
            reply.installation = try installRegistry(provider, version: version)
        case .uninstall(let provider): reply.installation = try uninstall(provider)
        case .install(let provider): reply.installation = try installProvider(provider)
        case .automations(let agent):
            reply.automations = state.automations?.values.map(\.rule).filter { $0.agent == agent }
                .sorted { $0.id.uuidString < $1.id.uuidString } ?? []
        case .saveAutomation(let rule):
            try saveAutomation(rule, owner: device)
        case .removeAutomation(let id):
            next.automations?[id] = nil
            try commit(next)
        case .removeAgent(let id):
            guard !runs.values.contains(where: {
                $0.phase.active && ($0.submission.agent == id || $0.submission.delegatedBy == id || $0.assignmentOwner == id)
            }) else {
                throw RuntimeFailure("Finish this agent’s active runs before deleting it.")
            }
            let oldAvatar = next.agents.removeValue(forKey: id)?.avatarRevision
            next.assignments = next.assignments?.filter { $0.value.owner != id }
            next.automations = next.automations?.filter { $0.value.rule.agent != id }
            try commit(next)
            if let oldAvatar { try? FileManager.default.removeItem(at: avatarFile(oldAvatar)) }
            try? await memory.remove(id)
        case .saveAgentLook(let id, let expected, let revision, let look, let png):
            guard var profile = state.agents[id] else { throw RuntimeFailure("Unknown agent") }
            guard profile.petLookId == expected, profile.avatarRevision == revision else {
                throw RuntimeFailure("The avatar changed on another device. Reopen Avatar Studio.")
            }
            profile.petLookId = look
            reply.agents = [try saveProfile(profile, artwork: png)]
        case .saveAgent(var profile), .saveAgentProfile(var profile, _), .saveAgentWithArtwork(var profile, _, _):
            switch command {
            case .saveAgentProfile(_, let expected), .saveAgentWithArtwork(_, let expected, _):
                guard let current = state.agents[profile.id] else { break }
                if profile.memory == expected {
                    profile.memory = current.memory
                } else if current.memory != expected && current.memory != profile.memory {
                    throw RuntimeFailure("Memory changed on another device. Reload before saving.")
                }
            default: break
            }
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, profile.name.count <= 128,
                (profile.symbol?.count ?? 0) <= 128, (profile.colorHex?.count ?? 0) <= 10,
                profile.model.map({ !$0.hasPrefix("-") && $0.count <= 256 }) ?? true,
                profile.prompt.utf8.count <= 65_000
            else {
                throw RuntimeFailure("Invalid agent profile")
            }
            let artwork: Data? = if case .saveAgentWithArtwork(_, _, let png) = command { png } else { nil }
            let saved = try saveProfile(profile, artwork: artwork)
            if case .saveAgent = command { break }
            reply.agents = [saved]
        case .saveAgentMemory(let id, let memory, let expected):
            guard var profile = state.agents[id] else { throw RuntimeFailure("Unknown agent") }
            guard profile.memory == expected else {
                throw RuntimeFailure("Memory changed on another device. Reload before saving.")
            }
            profile.memory = memory
            guard profile.prompt.utf8.count <= 65_000 else { throw RuntimeFailure("Agent memory is too long") }
            next.agents[id] = profile
            try commit(next)
            reply.agents = [profile]
        case .agentMemory(let id, let request):
            reply.memory = try await answerMemory(request, agent: id)
        case .workspaces:
            reply.workspaces = try state.folders.map {
                workspaceInfo($0.key, try folder($0.key))
            }
        case .setGitHubAccess(let id, let repository, let credential):
            try setGitHubAccess(id, repository: repository, credential: credential)
            reply.workspaces = [workspaceInfo(id, try folder(id))]
        case .taskBoard(let id), .saveTaskBoard(let id, _, _):
            // Keep the board outside Git and the directory mounted into agent jobs.
            _ = try folder(id)
            reply = try Workspace.files(taskBoards, path: id.uuidString + ".json", command: command)
        case .link(let id, let name, let flowcyProjectID):
            let url = try Workspace.folder(name, under: workspaces, create: false)
            try register(id, name, flowcyProjectID: flowcyProjectID)
            reply.workspaces = [workspaceInfo(id, url)]
        case .clone(let id, let repo, let name, let branch, let credential, let flowcyProjectID):
            if let denied = try await clone(
                id, repository: repo, folder: name, branch: branch, credential: credential)
            {
                return denied
            }
            try authorize(command, device: device)
            try register(id, name, flowcyProjectID: flowcyProjectID)
            reply.workspaces = [workspaceInfo(id, try folder(id))]
        case .fileMetadata(let id, let path), .readRange(let id, let path, _, _, _):
            reply = try await Workspace.transfer(folder(id), path: path, command: command)
            try authorize(command, device: device)
        case .list(let id, let path), .read(let id, let path), .save(let id, let path, _, _),
            .rename(let id, let path, _, _), .delete(let id, let path, _):
            reply = try Workspace.files(folder(id), path: path, command: command)
        case .changes(let id):
            let dir = try folder(id)
            let changes =
                try Workspace.inspect(
                    dir, [["status", "--short"], ["diff", "--no-ext-diff", "--no-textconv"]]
                ).joined(separator: "\n")
            reply.data = Data(changes.utf8)
        case .conversations(let cursor, let limit):
            let assignments = device.map {
                state.devices[$0]?.isSuperset(of: RuntimeCapability.subagents.permissions) == true
            } ?? true
            reply = try conversations.page(after: cursor, limit: limit, assignments: assignments, runs: runs)
        case .history(let reference, let after, let event, let limit):
            reply = try conversations.history(reference, after: after, event: event, limit: limit, runs: runs)
        case .runs:
            let assignments = device.map {
                state.devices[$0]?.isSuperset(of: RuntimeCapability.subagents.permissions) == true
            } ?? true
            let visible = runs.values.filter { assignments || !$0.isAssignment }
            reply.runs = visible.sorted { $0.created < $1.created }.map { run in
                var summary = run
                summary.events = []
                return summary
            }
        case .shareAgentFiles(let share): reply.runs = [try await receiveFiles(share, device: device)]
        case .submit(let submission): reply.runs = [try submit(submission, device: device)]
        case .call(let action):
            let (call, run) = try voiceCall(action, device: device)
            reply.call = call
            if case .start = action { reply.runs = [run] }
        case .fetch(let id, let after):
            guard var run = runs[id] else { throw RuntimeFailure("Unknown run") }
            if after > 0 && after <= run.events.count { run.events = Array(run.events.dropFirst(after)) }
            reply.runs = [run]
        case .decide(let id, let approval, let allow):
            try decide(id, approval, allow: allow)
        case .interrupt(let id):
            guard runs[id]?.phase.active == true else { throw RuntimeFailure("No active run") }
            try finish(id, phase: .interrupted)
        }
        return reply
    }

    func folder(_ id: UUID) throws -> URL {
        guard let name = state.folders[id] else { throw RuntimeFailure("Unknown workspace") }
        return try Workspace.folder(name, under: workspaces, create: false)
    }

    private func register(_ id: UUID, _ name: String, flowcyProjectID: String?) throws {
        guard state.folders[id] == nil || state.folders[id] == name else {
            throw RuntimeFailure("Project is already linked")
        }
        var next = state
        next.folders[id] = name
        if let flowcyProjectID, !flowcyProjectID.isEmpty {
            if next.flowcyProjectIDs == nil { next.flowcyProjectIDs = [:] }
            next.flowcyProjectIDs?[id] = flowcyProjectID
        }
        try commit(next)
    }
}

extension RuntimeCommand {
    var mutates: Bool {
        switch self {
        case .agentMemory(_, let request): request.changesMemory
        case .docker(let op):
            if case .action = op { true } else { false }
        case .kubernetes(let op):
            switch op {
            case .useContext, .perform: true
            default: false
            }
        case .fileMetadata, .readRange, .agentAttachment, .agentApps, .agentBrowserFrame, .call(.poll), .call(.end),
            .terminal(.list), .terminal(.output): false
        case .login(.poll), .invite(.poll), .maintenance, .preview(.list), .preview(.exchange), .preview(.close), .resources, .status,
            .runs, .conversations, .history, .taskBoard,
            .automations, .agents, .agentArtwork, .devices, .workspaces, .fetch, .list, .read, .changes:
            false
        default: true
        }
    }
    var permissions: Set<RuntimePermission> {
        switch self {
        case .fileMetadata, .readRange: RuntimeCapability.fileRanges.permissions
        case .agentAttachment: RuntimeCapability.agentTools.permissions
        case .agentApps: RuntimeCapability.agentApps.permissions
        case .terminal: RuntimeCapability.agentTerminals.permissions
        case .agentBrowserFrame: RuntimeCapability.agentLiveBrowser.permissions
        case .automations, .saveAutomation, .removeAutomation: RuntimeCapability.agentAutomation.permissions
        case .prepareWhatsApp: RuntimeCapability.whatsApp.permissions
        case .agentMemory: RuntimeCapability.agentMemoryDatabase.permissions
        case .saveAgentMemory, .saveAgentProfile, .saveAgentWithArtwork, .saveAgentLook: [.projects, .agents]
        case .agentArtwork: RuntimeCapability.agentArtwork.permissions
        case .removeAgent: [.agents]
        case .preview: [.previews]
        case .maintenance, .schedule, .update, .restart, .isolate: [.maintenance]
        case .docker(let op):
            if case .action = op { [.maintenance] } else { RuntimeCapability.docker.permissions }
        case .kubernetes(let op):
            switch op {
            case .useContext, .perform: [.maintenance]
            default: RuntimeCapability.kubernetes.permissions
            }
        case .status: [.status]
        case .refreshModels: RuntimeCapability.modelRefresh.permissions
        case .agents, .workspaces, .taskBoard, .list, .read, .changes: [.projects]
        case .shareAgentFiles: RuntimeCapability.agentSharedFiles.permissions
        case .submit(let submission) where submission.delegatedBy != nil: RuntimeCapability.subagents.permissions
        case .call: RuntimeCapability.voiceCalls.permissions
        case .submit, .interrupt: [.projects, .execute]
        case .fetch, .runs, .conversations, .history: [.projects, .execute]
        case .decide: [.approve]
        case .resources, .connectMCP, .rollbackSkill, .configure, .editResource, .removeResource, .install, .uninstall, .installRegistry, .account, .login, .saveAgent: [.agents]
        case .save, .saveTaskBoard, .rename, .delete, .link, .clone, .setGitHubAccess: [.projects, .modify]
        case .devices, .revoke, .grant, .join, .invite: [.devices]
        }
    }
}
