@_exported import AgentMemory
import Foundation

extension AgentMemoryNote.Kind {
    public var displayName: LocalizedStringResource {
        switch self {
        case .preference: "Preference"
        case .fact: "Fact"
        case .decision: "Decision"
        case .note: "Note"
        }
    }
}
