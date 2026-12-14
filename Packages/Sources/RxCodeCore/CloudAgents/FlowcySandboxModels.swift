import Foundation

public enum SandboxFilter: String, CaseIterable, Sendable {
    case all, active, succeeded, failed, terminated
}

public struct SandboxSession: Codable, Identifiable, Sendable {
    public let id: String
    public let userId: String?
    public let agentId: String?
    public let agentName: String?
    public let conversationId: String?
    public let provider: String
    public let externalSandboxId: String?
    public let source: String
    public let title: String?
    public let image: String?
    public let runtime: String
    public let command: String
    public var status: String
    public let timeoutMs: Int?
    public let idleTimeoutMs: Int?
    public var durationMs: Int?
    public let estimatedCostUsd: Double?
    public var exitCode: Int?
    public let stdout: String?
    public let stderr: String?
    public let outputAttachmentIds: [String]?
    public var error: String?
    public let metadata: [String: JSONValue]?
    public let lastActivityAt: String?
    public let createdAt: String
    public var finishedAt: String?
    public var terminatedAt: String?

    public var isActive: Bool { status == "starting" || status == "running" }

    public mutating func apply(_ update: SandboxStatusUpdate) {
        status = update.status
        exitCode = update.exitCode
        durationMs = update.durationMs
        error = update.error
        finishedAt = update.finishedAt
        terminatedAt = update.terminatedAt
    }
}

public struct SandboxPage: Codable, Sendable {
    public struct Pagination: Codable, Sendable {
        public let nextCursor: String?
        public let hasMore: Bool
    }

    public struct Summary: Codable, Sendable {
        public let total: Int
        public let active: Int
        public let succeeded: Int
        public let failed: Int
        public let terminated: Int
        public let activeProvider: String?
        public let openSandboxConfigured: Bool?
        public let scaleToZeroEnabled: Bool?
    }

    public let items: [SandboxSession]
    public let pagination: Pagination
    public let summary: Summary
}

public struct SandboxDetail: Codable, Sendable {
    public let session: SandboxSession
    public let logs: [SandboxLog]
    public let outputFiles: [SandboxOutputFile]
}

public struct SandboxLog: Codable, Sendable {
    public let id: String?
    public let seq: Int
    public let stream: String
    public let text: String
    public let createdAt: String?
}

public struct SandboxOutputFile: Codable, Identifiable, Sendable {
    public let id: String
    public let filename: String
    public let contentType: String?
    public let sizeBytes: Int64?
    public let status: String
    public let downloadPath: String?
}

public struct SandboxStatusUpdate: Codable, Sendable {
    public let status: String
    public let exitCode: Int?
    public let durationMs: Int?
    public let error: String?
    public let finishedAt: String?
    public let terminatedAt: String?
}

public enum SandboxLogEvent: Sendable {
    case log(SandboxLog)
    case status(SandboxStatusUpdate)
    case done(String)
}
