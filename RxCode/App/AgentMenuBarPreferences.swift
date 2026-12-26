import Foundation
import Observation
import RxCodeCore

/// Process-wide settings for the shared local-agent macOS menu bar item.
@MainActor
@Observable
final class AgentMenuBarPreferences {
    static let shared = AgentMenuBarPreferences()

    static let enabledKey = "showAgentMenuBarExtra"
    static let selectedAgentIDKey = "agentMenuBarSelectedAgentID"

    @ObservationIgnored private let defaults: UserDefaults

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
        }
    }

    var selectedAgentID: UUID? {
        didSet {
            guard selectedAgentID != oldValue else { return }
            if let selectedAgentID {
                defaults.set(selectedAgentID.uuidString, forKey: Self.selectedAgentIDKey)
            } else {
                defaults.removeObject(forKey: Self.selectedAgentIDKey)
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.selectedAgentID = defaults.string(forKey: Self.selectedAgentIDKey).flatMap(UUID.init(uuidString:))
    }

    /// Resolves the agent shown in the menu bar popover: the user's explicit
    /// selection when still present, otherwise the first local agent.
    func resolvedAgent(in profiles: [AgentProfile]) -> AgentProfile? {
        if let selectedAgentID, let match = profiles.first(where: { $0.id == selectedAgentID }) {
            return match
        }
        return profiles.first
    }
}
