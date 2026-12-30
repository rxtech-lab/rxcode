import Foundation

/// A schedule or event subscription owned by a personal agent on this machine.
public struct AgentAutomation: Codable, Identifiable, Equatable, Sendable {
    public enum Trigger: String, Codable, CaseIterable, Sendable {
        case once, hourly, daily, weekly
        case completed, failed, interrupted, changes

        public var isSchedule: Bool {
            switch self {
            case .once, .hourly, .daily, .weekly: true
            default: false
            }
        }
    }

    public let id: UUID
    public let agent: UUID
    public var workspace: UUID?
    public var trigger: Trigger
    public var prompt: String
    public var enabled: Bool
    public var nextFire: Date
    public var timeZone: String
    public var lastError: String?

    public init(
        id: UUID = UUID(), agent: UUID, trigger: Trigger, prompt: String,
        nextFire: Date = .now, timeZone: String = TimeZone.current.identifier
    ) {
        self.id = id
        self.agent = agent
        self.trigger = trigger
        self.prompt = prompt
        self.enabled = true
        self.nextFire = nextFire
        self.timeZone = timeZone
    }
}
