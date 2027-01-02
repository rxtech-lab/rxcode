import AgentMemory
import Foundation

public enum RuntimePermission: String, CaseIterable, Codable, Sendable {
    case status, projects, modify, execute, approve, agents, previews, maintenance, devices

    /// What a device paired by invitation can do until someone changes it.
    public static let invited: Set<Self> = [.status, .projects, .modify, .execute, .approve]
}

/// Only the portable part of a personal agent. Never transfer local paths,
/// history, hooks, environment variables or provider credentials implicitly.
public struct RuntimeAgent: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public var symbol: String?
    public var colorHex: String?
    /// Built-in looks only need an ID. Custom artwork is fetched separately.
    public var petLookId: String?
    public var avatarRevision: UUID?
    /// Only sent by profile editors. Omitted by older clients and never stored on the host.
    public var avatarBaseline: RuntimeAvatarBaseline?
    public var personality: String?
    public var tone: String?
    public var memory: String?
    public let instructions: String
    public var provider: RuntimeProvider
    public var model: String?
    public init(
        id: UUID, name: String, instructions: String, provider: RuntimeProvider, model: String?
    ) {
        self.id = id
        self.name = name
        self.instructions = instructions
        self.provider = provider
        self.model = model
    }
}

public struct RuntimeWorkspace: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let path: String
    public let branch: String?
    public let revision: String?
    public let dirty: Bool
    /// Optional for older hosts. These identify a checkout for display only.
    public let repositoryID: String?
    public let flowcyProjectID: String?
    public var githubRepository: String?
    public var githubMethod: RuntimeGitHubMethod?
    public init(id: UUID, path: String, branch: String?, revision: String?, dirty: Bool,
                repositoryID: String? = nil, flowcyProjectID: String? = nil) {
        self.id = id
        self.path = path
        self.branch = branch
        self.revision = revision
        self.dirty = dirty
        self.repositoryID = repositoryID
        self.flowcyProjectID = flowcyProjectID
    }

    /// Compare SSH and HTTPS origins without transmitting a remote URL or its credentials.
    public static func repositoryID(for origin: String) -> String? {
        var address = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = address.wholeMatch(of: /(?:[\w.-]+@)?([\w.-]+):\/?([^\/].*)/) {
            address = "ssh://\(match.1)/\(match.2)"
        }
        guard let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
              let defaultPort = ["https": 443, "http": 80, "ssh": 22, "git": 9418][scheme],
              var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        var path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if host == "ssh.github.com", scheme == "ssh", url.port == 443 || url.port == nil {
            host = "github.com"
        } else if let port = url.port, port != defaultPort {
            host += ":\(port)"
        }
        if host == "github.com" { path = path.lowercased() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              host != "github.com" || parts.count == 2 else { return nil }
        return Data("\(host)/\(path)".utf8).runtimeDigest
    }
}

public enum RuntimePermissionMode: String, Codable, Sendable {
    case auto, ask
}

public struct RuntimeSubmission: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let workspace: UUID?
    public let agent: UUID?
    /// For assignments, the agent that owns the work. `agent` is the helper
    /// running it and `parent` still refers to a previous turn in that session.
    public let delegatedBy: UUID?
    public let parent: UUID?
    public let taskID: UUID?
    /// Stable across turns. The original request stays unchanged for idempotent retries.
    public let conversationID: UUID?
    public let provider: RuntimeProvider
    public let model: String?
    public let prompt: String
    /// Omit the default for older peers. The host requires approval access for Auto.
    /// Both ends must support explicit chat delivery before the model's prose is hidden.
    public var agentTools: Bool?
    public let permissionMode: RuntimePermissionMode?
    public init(
        id: UUID = UUID(), workspace: UUID? = nil, agent: UUID? = nil, parent: UUID? = nil,
        provider: RuntimeProvider, model: String? = nil, prompt: String, taskID: UUID? = nil,
        delegatedBy: UUID? = nil, conversationID: UUID? = nil, permissionMode: RuntimePermissionMode? = nil
    ) {
        self.id = id
        self.workspace = workspace
        self.agent = agent
        self.delegatedBy = delegatedBy
        self.parent = parent
        self.taskID = taskID
        self.conversationID = conversationID
        self.provider = provider
        self.model = model
        self.prompt = prompt
        self.permissionMode = permissionMode
    }
}

public struct RuntimeApproval: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let detail: String
    public let expires: Date
    public init(detail: String, expires: Date) {
        self.id = UUID()
        self.detail = detail
        self.expires = expires
    }
}

public struct RuntimeRun: Identifiable, Codable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case accepted, running, waiting, completed, failed, interrupted
        public var active: Bool { self == .running || self == .accepted || self == .waiting }
    }
    public struct Event: Identifiable, Codable, Sendable {
        public enum Kind: String, Codable, Sendable { case text, tool, status, decision, changes }
        public let id: Int
        public let kind: Kind
        public let text: String
        public let tool: RuntimeToolEvent?
        /// Set on what the caller said during a voice call. Those events use the
        /// status kind, so that older clients don't attribute them to the agent.
        public var delivery: RuntimeAgentDelivery?
        public let fromUser: Bool?
        public init(id: Int, kind: Kind, text: String, tool: RuntimeToolEvent? = nil, fromUser: Bool? = nil) {
            self.tool = tool
            self.fromUser = fromUser
            self.id = id
            self.kind = kind
            self.text = text
        }
    }
    public let id: UUID
    public let submission: RuntimeSubmission
    /// Assigned by the host, including when the sender omitted it.
    public var conversationID: UUID?
    public let created: Date
    /// Assigned exclusively by the host so clients cannot impersonate background work.
    public var assignmentOwner: UUID?
    public var assignmentID: UUID?
    public var isAssignmentReport: Bool?
    public var automationID: UUID?
    public var trigger: AgentAutomation.Trigger?
    public var isPersonalAgentMessage: Bool {
        submission.agent != nil && submission.workspace == nil && submission.delegatedBy == nil && automationID == nil
    }
    /// First provider acknowledgement of a personal message. Older journals omit this.
    public var agentReadAt: Date?
    /// A live voice call instead of a written message. Omitted for messages.
    public var voiceCall: Bool?
    public var phase: Phase = .accepted
    public var session: String?
    public var account: UUID?
    /// Why the run failed, when the runtime knows.
    public var failure: String?
    public var pending: RuntimeApproval?
    public var events: [Event] = []
    public init(submission: RuntimeSubmission) {
        id = UUID()
        self.submission = submission
        created = Date()
    }
}

/// The latest provider installation. It outlives the request that started it.
public struct RuntimeInstallation: Codable, Identifiable, Sendable, Equatable {
    /// A snapshot of the current step. Package managers do not expose an aggregate download size.
    public struct Progress: Codable, Sendable, Equatable {
        public enum Phase: String, Codable, Sendable {
            case resolving, downloading, extracting, installing, verifying
        }
        public var phase: Phase
        public var downloadedBytes: Int64?
        public var totalBytes: Int64?
        public var bytesPerSecond: Int64?
        public var packagesFetched: Int?

        public init(_ phase: Phase) { self.phase = phase }
    }

    public let id: UUID
    public let provider: RuntimeProvider
    public var uninstalling: Bool?
    /// Absent for older runtimes, removals and completed jobs.
    public var progress: Progress?
    public var finished = false
    public var error: String?
    public init(id: UUID = UUID(), provider: RuntimeProvider, finished: Bool = false, error: String? = nil) {
        self.id = id
        self.provider = provider
        self.finished = finished
        self.error = error
    }
}

public struct RuntimeStatus: Codable, Sendable {
    public let name: String
    public let system: String
    public let architecture: String
    public let version: String
    public let cores: Int
    public let memory: UInt64
    public let uptime: Double
    public let availableDisk: UInt64?
    public let active: Int
    public let pending: Int
    public let installed: [RuntimeProvider]
    public let permissions: Set<RuntimePermission>
    public let lingers: Bool?
    /// Absent on runtimes that finish an installation before replying.
    public let installation: RuntimeInstallation?
    public let clients: [RuntimeClient]?
    /// Models offered by installed clients. Older runtimes may report only ACP clients or omit this field.
    public let models: [RuntimeModelCatalog]?
    /// Absent on runtimes that always run agents directly on the server.
    public let isolation: RuntimeIsolation?
    /// String IDs let older clients ignore newly advertised features. An explicit
    /// empty set means no features, while a missing set denotes a legacy runtime.
    public var capabilities: Set<String>?
    public var agentAutomation: Bool?
    public var subagents: Bool?
    /// Whether a paired device can invite others. Absent on runtimes that only
    /// invite from the terminal, which can't decode `RuntimeCommand.invite`.
    public let invites: Bool?
    public init(
        name: String, system: String, architecture: String, version: String, cores: Int, memory: UInt64,
        uptime: Double, availableDisk: UInt64?, active: Int, pending: Int, installed: [RuntimeProvider],
        permissions: Set<RuntimePermission>, lingers: Bool?, installation: RuntimeInstallation? = nil, clients: [RuntimeClient]? = nil,
        models: [RuntimeModelCatalog]? = nil, isolation: RuntimeIsolation? = nil, invites: Bool? = nil,
        capabilities: Set<RuntimeCapability>? = nil
    ) {
        self.name = name
        self.system = system
        self.architecture = architecture
        self.version = version
        self.cores = cores
        self.memory = memory
        self.uptime = uptime
        self.availableDisk = availableDisk
        self.active = active
        self.pending = pending
        self.installed = installed
        self.permissions = permissions
        self.lingers = lingers
        self.installation = installation
        self.clients = clients
        self.models = models
        self.isolation = isolation
        self.invites = invites
        self.capabilities = capabilities.map { Set($0.map(\.rawValue)) }
    }
}

public enum RuntimePreview: Codable, Sendable {
    case list
    case open(UUID, UInt16)
    case exchange(UUID, Int, Data)
    case close(UUID)
}

/// Lets a device that manages access pair another one, as `rxcode pair` does.
public enum RuntimeInvite: Codable, Sendable {
    /// The caller passes the addresses it reaches the runtime at. Replaces its
    /// previous invitation.
    case open(direct: URL?, relay: URL?)
    /// Returns the confirmation code once a device has used the invitation.
    case poll(UUID)
    case confirm(UUID, code: String)
    /// Only offered when the pairing administrator explicitly enables agent management.
    case confirmWithAgents(UUID, code: String)
    case cancel(UUID)
}

public enum RuntimeCommand: Codable, Sendable {
    case maintenance
    case schedule(RuntimeSchedule)
    case update, restart
    case isolate(Bool, image: String?)
    case docker(RuntimeDockerCommand)
    case kubernetes(RuntimeKubernetesCommand)
    case preview(RuntimePreview)
    /// Watch and use the terminals that a personal agent opened.
    case terminal(RuntimeTerminalCommand)
    /// A personal agent's current read-only browser image. No revision means
    /// no page. An unchanged revision omits the image bytes.
    case agentAttachment(run: UUID, file: UUID, offset: Int64, count: Int)
    case agentBrowserFrame(agent: UUID, run: UUID, after: String?)
    case join(invitation: UUID, proof: Data)
    case invite(RuntimeInvite)
    case status, workspaces, agents, runs
    case agentApps(UUID)
    /// Explicit retry from a picker. Normal discovery uses the cached status.
    case refreshModels(RuntimeProvider)
    /// A workspace without a saved board returns nil data and revision.
    case taskBoard(UUID)
    /// Pass the previous revision, or nil to create. Returns the new revision.
    case saveTaskBoard(UUID, data: Data, revision: String?)
    case saveAgent(RuntimeAgent)
    /// Unchanged memory follows the latest revision on the host. Edits compare against the original.
    case saveAgentProfile(RuntimeAgent, expectedMemory: String?)
    case saveAgentWithArtwork(RuntimeAgent, expectedMemory: String?, png: Data)
    case saveAgentLook(UUID, expectedLook: String?, expectedRevision: UUID?, look: String?, png: Data?)
    case agentArtwork(UUID, revision: UUID)
    /// Update only the memory field if it still matches the editor's original value.
    case saveAgentMemory(UUID, memory: String?, expected: String?)
    /// Notes, documents and the graph that an agent remembers. Requires `agentMemoryDatabase`.
    case agentMemory(UUID, AgentMemoryRequest)
    case removeAgent(UUID)
    case prepareWhatsApp(agent: UUID)
    case automations(UUID)
    case saveAutomation(AgentAutomation)
    case removeAutomation(UUID)
    case resources
    case configure(RuntimeResource)
    case connectMCP(RuntimeResource, credentials: RuntimeMCPCredentials?, revision: String?)
    /// Nil revision creates a new item. A nil replacement removes a matching item.
    case editResource(UUID, replacement: RuntimeResource?, revision: String?)
    case removeResource(UUID)
    case rollbackSkill(UUID, revision: String)
    case install(RuntimeProvider)
    case uninstall(RuntimeProvider)
    case installRegistry(RuntimeProvider, version: String)
    case account(RuntimeProvider, RuntimeAccountAction)
    case login(RuntimeLogin)
    case link(id: UUID, folder: String, flowcyProjectID: String? = nil)
    case clone(id: UUID, repository: String, folder: String, branch: String?, credential: RuntimeGitCredential? = nil,
               flowcyProjectID: String? = nil)
    case setGitHubAccess(UUID, repository: String, credential: RuntimeGitCredential?)
    case list(UUID, path: String)
    case read(UUID, path: String)
    case fileMetadata(UUID, path: String)
    case readRange(UUID, path: String, revision: String, offset: Int64, count: Int)
    case save(UUID, path: String, data: Data, revision: String?)
    case rename(UUID, path: String, name: String, revision: String)
    case delete(UUID, path: String, revision: String)
    case changes(UUID)
    case conversations(after: RuntimeConversationCursor?, limit: Int)
    case history(UUID, after: UUID?, event: Int, limit: Int)
    case shareAgentFiles(RuntimeFileShare)
    case submit(RuntimeSubmission)
    case call(RuntimeCall)
    case fetch(UUID, after: Int)
    case decide(UUID, approval: UUID, allow: Bool)
    case interrupt(UUID)
    case devices
    case revoke(String)
    case grant(String, Set<RuntimePermission>)
}

public struct RuntimeReply: Codable, Sendable {
    public var invitation: RuntimeInvitation?
    public var login: RuntimeLoginPrompt?
    public var schedule: RuntimeSchedule?
    public var managed: Bool?
    public var ports: [UInt16]?
    public var resources: [RuntimeResource]?
    public var error: String?
    /// Set along with `error` when a clone needs a Git sign-in.
    public var gitAccess: RuntimeGitAccess?
    public var whatsAppHostHash: String?
    public var code: String?
    public var status: RuntimeStatus?
    public var installation: RuntimeInstallation?
    public var workspaces: [RuntimeWorkspace]?
    public var agents: [RuntimeAgent]?
    public var automations: [AgentAutomation]?
    public var memory: AgentMemoryReply?
    public var runs: [RuntimeRun]?
    public var call: RuntimeCallState?
    public var conversations: [RuntimeConversation]?
    public var cursor: RuntimeConversationCursor?
    public var more: Bool?
    public var files: [String]?
    public var fileMetadata: RuntimeFileMetadata?
    public var data: Data?
    public var terminal: RuntimeTerminalReply?
    public var docker: RuntimeDockerReply?
    public var kubernetes: RuntimeKubernetesReply?
    public var revision: String?
    public var devices: [String: Set<RuntimePermission>]?
    public init(error: String? = nil) { self.error = error }
}

public struct RuntimeFailure: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
