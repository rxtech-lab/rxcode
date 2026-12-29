import Foundation

/// A device's complete WebRTC offer for a live voice call with a personal agent.
/// Audio travels between the device and the provider. The runtime only signals,
/// runs the tools and records the transcript.
public struct RuntimeCallOffer: Codable, Identifiable, Sendable, Equatable {
    /// Also the submission ID of the recorded turn, so a repeated request is harmless.
    public let id: UUID
    public let agent: UUID
    public let parent: UUID?
    public let conversationID: UUID?
    public let sdp: String

    public init(id: UUID, agent: UUID, parent: UUID? = nil, conversationID: UUID? = nil, sdp: String) {
        self.id = id
        self.agent = agent
        self.parent = parent
        self.conversationID = conversationID
        self.sdp = sdp
    }
}

/// Starting returns immediately. The caller polls for the answer and keeps polling
/// while the call is open. The runtime ends a call that nobody follows anymore.
public enum RuntimeCall: Codable, Sendable {
    case start(RuntimeCallOffer)
    case poll(UUID)
    case end(UUID)
}

public struct RuntimeCallState: Codable, Sendable, Equatable {
    public let id: UUID
    public let phase: RuntimeRun.Phase
    /// The provider's SDP answer, once it accepts the call.
    public let answer: String?
    public let failure: String?

    public init(id: UUID, phase: RuntimeRun.Phase, answer: String? = nil, failure: String? = nil) {
        self.id = id
        self.phase = phase
        self.answer = answer
        self.failure = failure
    }
}

extension RuntimeRun {
    public var isVoiceCall: Bool { voiceCall == true }

    /// What each side said during a voice call, in order.
    public var spoken: [Event] {
        isVoiceCall ? events.filter { $0.fromUser == true || $0.kind == .text } : []
    }
}
