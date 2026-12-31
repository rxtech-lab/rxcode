import Foundation

/// Only accepted host calls produce a delivery. Provider tool traces are never receipts.
public struct RuntimeAgentDelivery: Codable, Sendable, Equatable {
    public struct File: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String
        public let size: Int
        public let digest: String
        public init(id: UUID, name: String, size: Int, digest: String) {
            self.id = id
            self.name = name
            self.size = size
            self.digest = digest
        }
    }

    public let tool: String
    public let arguments: [String: String]
    public let files: [File]

    public init(tool: String, arguments: [String: String], files: [File] = []) {
        self.tool = tool
        self.arguments = arguments
        self.files = files
    }
}

extension RuntimeRun {
    public var isAssignment: Bool { assignmentID != nil || submission.delegatedBy != nil }

    public var usesChatTools: Bool {
        submission.agentTools == true && isPersonalAgentMessage && !isVoiceCall && submission.taskID == nil
    }
}
