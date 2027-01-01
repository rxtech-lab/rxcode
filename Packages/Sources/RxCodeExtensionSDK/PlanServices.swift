import Foundation

public struct PlanAgentSelection: Hashable, Codable, Sendable {
    public var agentID: String
    public var providerID: String
    public var modelID: String
    public var runtimeID: String
    public var thinking: String?
    public var fast: Bool?

    public init(agentID: String, providerID: String, modelID: String, runtimeID: String,
                thinking: String? = nil, fast: Bool? = nil) {
        self.agentID = agentID
        self.providerID = providerID
        self.modelID = modelID
        self.runtimeID = runtimeID
        self.thinking = thinking
        self.fast = fast
    }
}

public struct PlanAgent: Codable, Sendable {
    public let selection: PlanAgentSelection
    public let name: String
    public let thinkingLevels: [String]
    public let unavailableReason: String?
    public init(selection: PlanAgentSelection, name: String, thinkingLevels: [String], unavailableReason: String?) {
        self.selection = selection
        self.name = name
        self.thinkingLevels = thinkingLevels
        self.unavailableReason = unavailableReason
    }
}

/// The host issues opaque capabilities only in response to a native user action.
/// Callers cannot substitute plan text, audio content, providers or destinations.
public enum PlanRequest: Codable, Sendable {
    case discover, voices(String), showPicker(UUID), selection(UUID)
    case start(UUID), status(UUID), cancel(UUID), resume(UUID), result(UUID), speech(UUID, Int)
}

public enum PlanReply: Codable, Sendable {
    case agents([PlanAgent]), voices([String]), pending(UUID), selected(PlanAgentSelection?)
    case status(String, Double), artifact(UUID)
}

extension RxCodeHost {
    public var agents: PlanServices { PlanServices(host: self) }
    public var ui: PlanServices { PlanServices(host: self) }
    public var flowcy: PlanServices { PlanServices(host: self) }
}

public struct PlanServices: Sendable {
    let host: RxCodeHost
    public var speech: Self { self }
    private func send(_ request: PlanRequest) async throws -> PlanReply {
        try await host.call(.plan, request, returning: PlanReply.self)
    }
    public func list() async throws -> [PlanAgent] {
        guard case .agents(let agents) = try await send(.discover) else { throw ExtensionCallError.invalidRequest }
        return agents
    }
    public func providers() async throws -> [String] { try await Set(list().map(\.selection.providerID)).sorted() }
    public func models(provider: String) async throws -> [PlanAgent] {
        try await list().filter { $0.selection.providerID == provider }
    }
    public func thinkingLevels(for selection: PlanAgentSelection) async throws -> [String] {
        try await list().first { $0.selection.modelID == selection.modelID &&
            $0.selection.providerID == selection.providerID && $0.selection.runtimeID == selection.runtimeID
        }?.thinkingLevels ?? []
    }
    public func availableVoices(language: String) async throws -> [String] {
        guard case .voices(let voices) = try await send(.voices(language)) else { throw ExtensionCallError.invalidRequest }
        return voices
    }
    public func showModelPicker(section: UUID) async throws -> PlanReply { try await send(.showPicker(section)) }
    public func selection(_ interaction: UUID) async throws -> PlanReply { try await send(.selection(interaction)) }
    public func startJob(approval: UUID) async throws -> PlanReply { try await send(.start(approval)) }
    public func jobStatus(_ job: UUID) async throws -> PlanReply { try await send(.status(job)) }
    public func cancelJob(_ job: UUID) async throws -> PlanReply { try await send(.cancel(job)) }
    public func resumeJob(_ job: UUID) async throws -> PlanReply { try await send(.resume(job)) }
    public func jobResult(_ job: UUID) async throws -> PlanReply { try await send(.result(job)) }
    public func generate(job: UUID, scene: Int) async throws -> PlanReply { try await send(.speech(job, scene)) }
}
