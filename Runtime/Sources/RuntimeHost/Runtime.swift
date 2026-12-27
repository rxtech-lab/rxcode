import Foundation
import RuntimeProtocol

public actor Runtime {
    struct State: Codable {
        var devices: [String: Set<RuntimePermission>] = [:]
        var schedule: RuntimeSchedule?
        var lastCheck: Date?
        var resources: [UUID: RuntimeResource]?
        var clients: [String: ClientSettings]?
        /// Nil keeps the default, which is to run jobs in Docker.
        var isolated: Bool?
        var image: String?
        var agents: [UUID: RuntimeAgent] = [:]
        var automations: [UUID: AutomationState]?
        var folders: [UUID: String] = [:]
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
    var processes = [UUID: AgentProcess]()
    var decisions = [UUID: (Data, Data)]()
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

    public init(root: URL, version: String = "dev", providerDirectory: URL? = nil) throws {
        self.providerDirectory = providerDirectory
        self.root = root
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
        let request = try identity.open(envelope, as: RuntimeCommand.self, now: now)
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
                if case .submit = request.body {
                    try authorize(request.body, device: device)
                } else if request.body.mutates {
                    guard !paused else { throw RuntimeFailure("Maintenance in progress") }
                    var next = state
                    next.replay = next.replay.filter { $0.value > now }
                    guard next.replay[request.id] == nil else {
                        throw RuntimeFailure("Request already processed")
                    }
                    next.replay[request.id] = request.timestamp.addingTimeInterval(90)
                    try commit(next)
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
        return try identity.seal(reply, to: device, request: request.id, now: now)
    }

    func authorize(_ command: RuntimeCommand, device: String?) throws {
        guard let device else { return }
        if case .revoke(let key) = command, key == device, state.devices[device] != nil { return }
        guard let access = state.devices[device], access.isSuperset(of: command.permissions) else {
            throw RuntimeFailure("Device lacks permission")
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
        case .preview(let operation):
            guard let device else { throw RuntimeFailure("Device required") }
            return try preview(operation, device: device)
        case .join: throw RuntimeFailure("Encrypted invitation required")
        case .invite(let action):
            guard let device else { throw RuntimeFailure("Paired device required") }
            reply = try invite(action, from: device)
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
                .agents, .manageAgents, .agentProfiles, .agentAvatars, .deleteAgents, .agentAutomation,
                .projects, .modifyProjects, .taskBoards, .modifyTaskBoards, .conversations, .approvals, .previews,
                .clients, .resources, .marketplaceResources, .isolation, .devices, .invites,
            ]
            if canUpdate { features.insert(.maintenance) }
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
        case .devices: reply.devices = state.devices
        case .grant(let key, let permissions):
            guard state.devices[key] != nil else { throw RuntimeFailure("Unknown device") }
            next.devices[key] = permissions
            if !permissions.isSuperset(of: Self.automationAccess) { next.disableRules(of: key) }
            try commit(next)
        case .revoke(let key):
            next.devices.removeValue(forKey: key)
            next.disableRules(of: key)
            try commit(next)
        case .agents: reply.agents = state.agents.values.sorted { $0.name < $1.name }
        case .resources:
            reply.resources = (state.resources ?? [:]).values.sorted { $0.name < $1.name }
        case .configure(let item): try configure(item)
        case .removeResource(let id):
            next.resources?[id] = nil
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
            guard !runs.values.contains(where: { $0.submission.agent == id && $0.phase.active }) else {
                throw RuntimeFailure("Finish this agent’s active runs before deleting it.")
            }
            next.agents[id] = nil
            next.automations = next.automations?.filter { $0.value.rule.agent != id }
            try commit(next)
        case .saveAgent(let profile):
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, profile.name.count <= 128,
                (profile.symbol?.count ?? 0) <= 128, (profile.colorHex?.count ?? 0) <= 10,
                profile.petLookId.map({ $0.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil }) ?? true,
                profile.model.map({ !$0.hasPrefix("-") && $0.count <= 256 }) ?? true,
                profile.prompt.utf8.count <= 65_000
            else {
                throw RuntimeFailure("Invalid agent profile")
            }
            next.agents[profile.id] = profile
            try commit(next)
        case .workspaces:
            reply.workspaces = try state.folders.map {
                Workspace.info(id: $0.key, root: try folder($0.key))
            }
        case .taskBoard(let id), .saveTaskBoard(let id, _, _):
            // Keep the board outside Git and the directory mounted into agent jobs.
            _ = try folder(id)
            reply = try Workspace.files(taskBoards, path: id.uuidString + ".json", command: command)
        case .link(let id, let name):
            let url = try Workspace.folder(name, under: workspaces, create: false)
            try register(id, name)
            reply.workspaces = [Workspace.info(id: id, root: url)]
        case .clone(let id, let repo, let name, let branch, let credential):
            if let denied = try await clone(
                id, repository: repo, folder: name, branch: branch, credential: credential)
            {
                return denied
            }
            try authorize(command, device: device)
            try register(id, name)
            reply.workspaces = [Workspace.info(id: id, root: try folder(id))]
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
        case .runs:
            reply.runs = runs.values.sorted { $0.created < $1.created }.map { run in
                var summary = run
                summary.events = []
                return summary
            }
        case .submit(let submission): reply.runs = [try submit(submission)]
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

    private func register(_ id: UUID, _ name: String) throws {
        guard state.folders[id] == nil || state.folders[id] == name else {
            throw RuntimeFailure("Project is already linked")
        }
        var next = state
        next.folders[id] = name
        try commit(next)
    }
}

extension RuntimeCommand {
    var mutates: Bool {
        switch self {
        case .login(.poll), .invite(.poll), .maintenance, .preview(.list), .preview(.exchange), .preview(.close), .resources, .status,
            .runs, .taskBoard,
            .automations, .agents, .devices, .workspaces, .fetch, .list, .read, .changes:
            false
        default: true
        }
    }
    var permissions: Set<RuntimePermission> {
        switch self {
        case .automations, .saveAutomation, .removeAutomation: Runtime.automationAccess
        case .removeAgent: [.agents]
        case .preview: [.previews]
        case .maintenance, .schedule, .update, .restart, .isolate: [.maintenance]
        case .status: [.status]
        case .agents, .workspaces, .taskBoard, .list, .read, .changes: [.projects]
        case .submit, .interrupt: [.projects, .execute]
        case .fetch, .runs: [.projects, .execute]
        case .decide: [.approve]
        case .resources, .configure, .removeResource, .install, .uninstall, .installRegistry, .account, .login, .saveAgent: [.agents]
        case .save, .saveTaskBoard, .rename, .delete, .link, .clone: [.projects, .modify]
        case .devices, .revoke, .grant, .join, .invite: [.devices]
        }
    }
}
