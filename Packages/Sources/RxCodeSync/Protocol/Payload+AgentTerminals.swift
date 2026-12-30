import Foundation
import RuntimeProtocol

/// Phone → Mac: watch or use a terminal of an agent conversation on the Mac.
public struct AgentTerminalRequest: Codable, Sendable {
    public let id: UUID
    public let sessionID: String
    public let command: RuntimeTerminalCommand

    public init(id: UUID = UUID(), sessionID: String, command: RuntimeTerminalCommand) {
        self.id = id
        self.sessionID = sessionID
        self.command = command
    }
}

/// Mac → phone: the reply to one request.
public struct AgentTerminalResult: Codable, Sendable {
    public let id: UUID
    public let reply: RuntimeTerminalReply?
    public let error: String?

    public init(id: UUID, reply: RuntimeTerminalReply? = nil, error: String? = nil) {
        self.id = id
        self.reply = reply
        self.error = error
    }
}
