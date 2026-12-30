import Foundation
import RxCodeCore

// MARK: - Agent hub

/// One agent as the phone's Chat tab lists it.
public struct AgentHubAgent: Codable, Sendable, Equatable, Identifiable {
    public static let maximumAvatarBytes = 48 * 1024
    public private(set) var avatarPNG: Data?
    /// Custom pet animation, three frames across each of the eight desktop motion rows.
    public private(set) var petSpritePNG: Data?
    public let petActivity: AgentActivitySnapshot?
    /// The paired phone fetches this immutable model separately from the thumbnail.
    public let petModelID: String?
    public let petReaction: PetReaction?
    public let petCustomPoses: [String]?
    public var capacities: [String]?
    public var profile: AgentProfile
    /// "Opus · high" style label of the agent's model.
    public var modelLabel: String
    /// The agent's conversation thread, when it has one.
    public var primarySessionId: String?
    public var lastMessagePreview: String?
    public var lastActivityAt: Date?
    public var isStreaming: Bool
    /// The agent finished a reply nobody has read yet.
    public var hasUnread: Bool
    /// A computer-use tool is running in one of the agent's threads, so the
    /// live screen is worth watching.
    public var isUsingComputer: Bool

    public var id: UUID { profile.id }

    public init(
        profile: AgentProfile,
        modelLabel: String,
        primarySessionId: String? = nil,
        lastMessagePreview: String? = nil,
        lastActivityAt: Date? = nil,
        isStreaming: Bool = false,
        hasUnread: Bool = false,
        avatarPNG: Data? = nil,
        petSpritePNG: Data? = nil,
        petActivity: AgentActivitySnapshot? = nil,
        petModelID: String? = nil,
        petReaction: PetReaction? = nil,
        petCustomPoses: [String]? = nil,
        isUsingComputer: Bool = false,
        capacities: [String]? = nil
    ) {
        self.capacities = capacities
        self.avatarPNG = avatarPNG.flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        self.petActivity = petActivity
        self.petModelID = petModelID
        self.petReaction = petReaction
        self.petCustomPoses = petCustomPoses
        self.petSpritePNG = petSpritePNG.flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        self.profile = profile
        self.modelLabel = modelLabel
        self.primarySessionId = primarySessionId
        self.lastMessagePreview = lastMessagePreview
        self.lastActivityAt = lastActivityAt
        self.isStreaming = isStreaming
        self.hasUnread = hasUnread
        self.isUsingComputer = isUsingComputer
    }

    private enum CodingKeys: String, CodingKey {
        case petModelID, petReaction, petCustomPoses
        case capacities, avatarPNG, petSpritePNG, petActivity, profile, modelLabel, primarySessionId, lastMessagePreview, lastActivityAt, isStreaming, hasUnread, isUsingComputer
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        avatarPNG = (try? c.decode(Data.self, forKey: .avatarPNG)).flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        petModelID = try? c.decode(String.self, forKey: .petModelID)
        petReaction = try? c.decode(PetReaction.self, forKey: .petReaction)
        petCustomPoses = try? c.decode([String].self, forKey: .petCustomPoses)
        petActivity = try? c.decode(AgentActivitySnapshot.self, forKey: .petActivity)
        petSpritePNG = (try? c.decode(Data.self, forKey: .petSpritePNG)).flatMap { $0.count <= Self.maximumAvatarBytes ? $0 : nil }
        capacities = try c.decodeIfPresent([String].self, forKey: .capacities)
        profile = try c.decode(AgentProfile.self, forKey: .profile)
        modelLabel = (try? c.decodeIfPresent(String.self, forKey: .modelLabel)) ?? ""
        primarySessionId = try? c.decodeIfPresent(String.self, forKey: .primarySessionId)
        lastMessagePreview = try? c.decodeIfPresent(String.self, forKey: .lastMessagePreview)
        lastActivityAt = try? c.decodeIfPresent(Date.self, forKey: .lastActivityAt)
        isStreaming = (try? c.decodeIfPresent(Bool.self, forKey: .isStreaming)) ?? false
        hasUnread = (try? c.decodeIfPresent(Bool.self, forKey: .hasUnread)) ?? false
        isUsingComputer = (try? c.decodeIfPresent(Bool.self, forKey: .isUsingComputer)) ?? false
    }
}

/// An event agents can follow, as the app's Events screens list it.
public struct AgentHookInfo: Codable, Sendable, Equatable, Identifiable {
    /// Stable name, as listed in `AgentProfile.hookSubscriptions`.
    public let name: String
    public let title: String
    public let summary: String
    public let systemImage: String

    public var id: String { name }

    public init(name: String, title: String, summary: String, systemImage: String) {
        self.name = name
        self.title = title
        self.summary = summary
        self.systemImage = systemImage
    }
}

/// Everything the phone shows about the Mac's agents.
public struct AgentHubSnapshot: Codable, Sendable, Equatable {
    public var workspaceID: String?
    public var projectGroups: [ProjectGroup]?
    public var groupContacts: [GroupMember]?
    public var agents: [AgentHubAgent]
    public var memory: [AgentMemoryNote]
    public var jobs: [AgentJob]
    /// Schedules owned by agents.
    public var apps: [AgentApp]?
    public var schedules: [ScheduledTask]
    public var remoteAccess: AgentRemoteAccessPolicy
    /// Whether the Mac granted Screen Recording and Accessibility, which live
    /// screen sharing and remote control need.
    public var canCaptureScreen: Bool
    public var canControlInput: Bool
    /// Events agents can follow. `nil` from a Mac that predates them.
    public var hooks: [AgentHookInfo]?
    /// Whether sending a message again with the same ID is safe. `nil` from a
    /// Mac that would pass it to the agent twice.
    public var recognizesRepeatedMessages: Bool?
    /// Whether this desktop can publish its personal Agent transcripts to the relay.
    public var supportsAgentRelay: Bool?
    /// Only advertised by Macs that accept read-only browser subscriptions.
    public var supportsLiveBrowser: Bool?
    /// Only advertised by Macs whose agents can share a terminal.
    public var supportsTerminals: Bool?
    /// A tag for comparing signed-in accounts inside the encrypted hub.
    public var agentRelayAccountTag: String?

    public init(
        workspaceID: String? = nil,
        agents: [AgentHubAgent] = [],
        memory: [AgentMemoryNote] = [],
        jobs: [AgentJob] = [],
        schedules: [ScheduledTask] = [],
        remoteAccess: AgentRemoteAccessPolicy = AgentRemoteAccessPolicy(),
        canCaptureScreen: Bool = false,
        canControlInput: Bool = false,
        hooks: [AgentHookInfo]? = nil,
        recognizesRepeatedMessages: Bool? = nil,
        supportsAgentRelay: Bool? = nil,
        agentRelayAccountTag: String? = nil
    ) {
        self.workspaceID = workspaceID
        self.agents = agents
        self.memory = memory
        self.jobs = jobs
        self.schedules = schedules
        self.remoteAccess = remoteAccess
        self.canCaptureScreen = canCaptureScreen
        self.canControlInput = canControlInput
        self.hooks = hooks
        self.recognizesRepeatedMessages = recognizesRepeatedMessages
        self.supportsAgentRelay = supportsAgentRelay
        self.agentRelayAccountTag = agentRelayAccountTag
    }

    private enum CodingKeys: String, CodingKey {
        case projectGroups, groupContacts
        case workspaceID, agents, memory, jobs, apps, schedules, remoteAccess, canCaptureScreen, canControlInput, hooks
        case recognizesRepeatedMessages, supportsAgentRelay, agentRelayAccountTag, supportsLiveBrowser, supportsTerminals
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectGroups = try? c.decodeIfPresent([ProjectGroup].self, forKey: .projectGroups)
        groupContacts = try? c.decodeIfPresent([GroupMember].self, forKey: .groupContacts)
        workspaceID = try? c.decode(String.self, forKey: .workspaceID)
        agents = (try? c.decodeIfPresent([AgentHubAgent].self, forKey: .agents)) ?? []
        memory = (try? c.decodeIfPresent([AgentMemoryNote].self, forKey: .memory)) ?? []
        jobs = (try? c.decodeIfPresent([AgentJob].self, forKey: .jobs)) ?? []
        apps = try? c.decode([AgentApp].self, forKey: .apps)
        schedules = (try? c.decodeIfPresent([ScheduledTask].self, forKey: .schedules)) ?? []
        remoteAccess = (try? c.decodeIfPresent(AgentRemoteAccessPolicy.self, forKey: .remoteAccess)) ?? AgentRemoteAccessPolicy()
        canCaptureScreen = (try? c.decodeIfPresent(Bool.self, forKey: .canCaptureScreen)) ?? false
        canControlInput = (try? c.decodeIfPresent(Bool.self, forKey: .canControlInput)) ?? false
        hooks = try? c.decodeIfPresent([AgentHookInfo].self, forKey: .hooks)
        recognizesRepeatedMessages = try? c.decodeIfPresent(Bool.self, forKey: .recognizesRepeatedMessages)
        supportsLiveBrowser = try? c.decodeIfPresent(Bool.self, forKey: .supportsLiveBrowser)
        supportsTerminals = try? c.decodeIfPresent(Bool.self, forKey: .supportsTerminals)
        supportsAgentRelay = try? c.decodeIfPresent(Bool.self, forKey: .supportsAgentRelay)
        agentRelayAccountTag = try? c.decodeIfPresent(String.self, forKey: .agentRelayAccountTag)
    }

    public func agent(id: UUID) -> AgentHubAgent? { agents.first { $0.id == id } }
    public func agent(for call: VoiceCallInvitation) -> AgentHubAgent? {
        guard case let .thread(_, session, _, workspace) = call.conversation,
              workspace == nil || workspaceID == nil || workspace == workspaceID else { return nil }
        if let id = call.agentProfileID { return agent(id: id) }
        let matches = agents.filter { $0.primarySessionId == session }
        return matches.count == 1 ? matches[0] : nil
    }

    public func memory(for agentId: UUID) -> [AgentMemoryNote] {
        memory.filter { $0.agentId == agentId }.sorted { $0.updatedAt > $1.updatedAt }
    }
    public func jobs(for agentId: UUID) -> [AgentJob] {
        jobs.filter { $0.agentId == agentId }.sorted { $0.createdAt > $1.createdAt }
    }
    public func schedules(for agentId: UUID) -> [ScheduledTask] {
        schedules.filter { $0.agentId == agentId }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Desktop → mobile: the current agent hub. Sent with every snapshot and
/// whenever an agent, note, job or schedule changes.
public struct AgentHubUpdatePayload: Codable, Sendable {
    public let snapshot: AgentHubSnapshot
    /// Monotonic per desktop launch, so a delayed older update is ignored.
    public let seq: UInt64?

    public init(snapshot: AgentHubSnapshot, seq: UInt64? = nil) {
        self.snapshot = snapshot
        self.seq = seq
    }
}

/// Mobile → desktop: one change or action in the agent hub.
public struct AgentRequestPayload: Codable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case refresh
        case projectGroup, groupDirectory
        case createAgent
        case avatarStudio
        case updateAgent
        case clearMessages
        case deleteMessage
        case deleteAgent
        /// Returns the agent's conversation thread, creating none.
        case openConversation
        /// Starts a fresh conversation thread for the next message.
        case newConversation
        /// Sends `text` to the agent's conversation, starting it when needed.
        case sendMessage
        case attachmentService
        case sendAttachment
        /// Creates a project thread with the supplied files on its first turn.
        case startThreadWithAttachments
        case fetchChatImage
        case fetchPetModel
        case addMemory
        case updateMemory
        case deleteMemory
        case memoryListScopes
        case memoryListCollections
        case memoryListDocuments
        case memoryReadGraph
        case memoryApplyGraph
        case upsertSchedule
        case deleteSchedule
        case setScheduleEnabled
        case manageApp
        case runSchedule
        case cancelJob
        /// Sends an assignment's unconfirmed message again.
        case retryJobDelivery
        /// Starts or stops the agent following `hookName`, per `enabled`.
        case setHookEnabled
        /// An operation from a newer phone build.
        case unsupported

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Operation(rawValue: raw) ?? .unsupported
        }
    }

    public let clientRequestID: UUID
    public enum AvatarCommand: Codable, Sendable {
        case imageModels
        case generate(prompt: String, referenceID: String?)
        case design(prompt: String, referenceID: String?, images: [Data], poses: [String], single: String?)
        case approve(id: String)
        case resume(referenceID: String?)
        case status
        case save(lookID: String)
        case stop, close
    }

    public var avatarCommand: AvatarCommand?
    public var avatarSessionID: UUID?
    public var avatarFormat: String?
    public var avatarDesignerKey: String?
    public var avatarImageKey: String?
    public var groupCommand: GroupCommand?
    public let operation: Operation
    public var agent: AgentProfile?
    public var agentID: UUID?
    public var previousMessageClearID: UUID?
    public var appCommand: AgentAppCommand?
    /// An explicit request to add a pending app for review. Never an approval.
    public var runtimeApp: RuntimeApp?

    public struct RuntimeApp: Codable, Sendable {
        public let owner: String
        public let definition: [String: JSONValue]

        public init(owner: String, definition: [String: JSONValue]) {
            self.owner = owner
            self.definition = definition
        }
    }
    public var text: String?
    public struct ChatImage: Codable, Sendable {
        public let sessionID: String
        public let messageID: UUID
        public let path: String
        /// Absent on older phones that automatically fetch images for list rows.
        public let isLinkPreview: Bool?
        public init(sessionID: String, messageID: UUID, path: String, isLinkPreview: Bool? = nil) {
            self.isLinkPreview = isLinkPreview
            self.sessionID = sessionID
            self.messageID = messageID
            self.path = path
        }
    }
    /// Only registration and ticket operations cross the paired connection.
    public enum AttachmentServiceRequest: Codable, Sendable {
        case register(size: Int)
        case downloadURL(ticket: String)
        case discard(ticket: String)
    }
    public var attachmentService: AttachmentServiceRequest?
    public var chatImage: ChatImage?
    public var messageDeletion: AgentMessageDeletion?
    public var messageSessionID: String?
    public var attachments: [AgentAttachmentReference]?
    public var attachment: AgentAttachmentReference?
    public var newSession: NewSessionRequestPayload?
    public var memory: AgentMemoryNote?
    public var memoryID: UUID?
    public var memoryProjectID: UUID?
    public var memoryCollection: String?
    public var memoryPageToken: String?
    public var graphChange: AgentMemoryGraph.Change?
    public var schedule: ScheduledTask?
    public var scheduleID: UUID?
    public var enabled: Bool?
    public var jobID: UUID?
    public var hookName: String?
    public var referencedProjectIDs: [UUID]?
    public var referencedCloudProjectIDs: [String]?

    public init(
        clientRequestID: UUID = UUID(),
        operation: Operation,
        agent: AgentProfile? = nil,
        agentID: UUID? = nil,
        text: String? = nil,
        attachment: AgentAttachmentReference? = nil,
        attachments: [AgentAttachmentReference]? = nil,
        chatImage: ChatImage? = nil,
        messageDeletion: AgentMessageDeletion? = nil,
        messageSessionID: String? = nil,
        attachmentService: AttachmentServiceRequest? = nil,
        memory: AgentMemoryNote? = nil,
        memoryID: UUID? = nil,
        memoryProjectID: UUID? = nil,
        memoryCollection: String? = nil,
        memoryPageToken: String? = nil,
        graphChange: AgentMemoryGraph.Change? = nil,
        schedule: ScheduledTask? = nil,
        scheduleID: UUID? = nil,
        enabled: Bool? = nil,
        jobID: UUID? = nil,
        hookName: String? = nil,
        referencedProjectIDs: [UUID]? = nil,
        referencedCloudProjectIDs: [String]? = nil
    ) {
        self.clientRequestID = clientRequestID
        self.operation = operation
        self.agent = agent
        self.agentID = agentID
        self.attachmentService = attachmentService
        self.chatImage = chatImage
        self.messageDeletion = messageDeletion
        self.messageSessionID = messageSessionID
        self.attachments = attachments
        self.attachment = attachment
        self.text = text
        self.memory = memory
        self.memoryID = memoryID
        self.memoryProjectID = memoryProjectID
        self.memoryCollection = memoryCollection
        self.memoryPageToken = memoryPageToken
        self.graphChange = graphChange
        self.schedule = schedule
        self.scheduleID = scheduleID
        self.enabled = enabled
        self.jobID = jobID
        self.hookName = hookName
        self.referencedProjectIDs = referencedProjectIDs?.isEmpty == false ? referencedProjectIDs : nil
        self.referencedCloudProjectIDs = referencedCloudProjectIDs?.isEmpty == false ? referencedCloudProjectIDs : nil
    }
}

/// Desktop → mobile: how an `AgentRequestPayload` ended.
public struct AgentResultPayload: Codable, Sendable {
    public struct MemoryScopeOption: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String

        public init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }
    }

    public struct MemoryCatalog: Codable, Sendable {
        public let activeStore: String
        public let collections: [MemoryCollectionSummary]

        public init(activeStore: String, collections: [MemoryCollectionSummary]) {
            self.activeStore = activeStore
            self.collections = collections
        }
    }

    public let clientRequestID: UUID
    public var groups: [ProjectGroup]?
    public var members: [GroupMember]?
    public let ok: Bool
    public let error: String?
    public let agentID: UUID?
    /// The conversation thread a send or open resolved to.
    public let sessionID: String?

    public var attachment: AgentAttachmentReference?

    public var messageID: UUID?
    public var registration: AgentAttachmentTransfer.Registration?
    public var downloadURL: URL?
    public var memoryScopes: [MemoryScopeOption]?
    public var memoryCatalog: MemoryCatalog?
    public var memoryPage: MemoryDatabasePage?
    public var memoryGraph: AgentMemoryGraph?
    public var avatarImageModels: [String: String]?
    public var avatarCatalogError: String?
    public var avatarProgress: String?
    public var appReviewCode: AgentAppCode?
    public var avatarLookID: String?
    public var avatarSpritePNG: Data?
    public var avatarDesign: AvatarDesign?
    public var avatarCustomPoses: [String]?

    public init(clientRequestID: UUID, ok: Bool, error: String? = nil, agentID: UUID? = nil, sessionID: String? = nil, attachment: AgentAttachmentReference? = nil) {
        self.attachment = attachment
        self.clientRequestID = clientRequestID
        self.ok = ok
        self.error = error
        self.agentID = agentID
        self.sessionID = sessionID
    }
}
