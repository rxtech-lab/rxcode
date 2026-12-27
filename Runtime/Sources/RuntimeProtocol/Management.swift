import Foundation

public struct RuntimeResource: Codable, Identifiable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case skill, mcp }
    public enum MCPTransport: String, Codable, Sendable {
        case stdio, http, sse

        public func supports(_ provider: RuntimeProvider) -> Bool {
            // Registry ACP clients negotiate the supported transports on initialize.
            self != .sse || provider != .codex
        }
    }
    public let id: UUID
    public var name: String
    public var kind: Kind
    public var provider: RuntimeProvider
    public var enabled: Bool
    public var content: String
    public var marketplaceSlug: String?
    /// Legacy MCP resources contain a command and one argument per line. HTTP
    /// and SSE store an HTTPS URL, which older hosts reject as a command.
    public var mcpTransport: MCPTransport?
    public init(
        id: UUID = UUID(), name: String, kind: Kind, provider: RuntimeProvider,
        enabled: Bool = true, content: String, marketplaceSlug: String? = nil,
        mcpTransport: MCPTransport? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.provider = provider
        self.enabled = enabled
        self.content = content
        self.marketplaceSlug = marketplaceSlug
        self.mcpTransport = mcpTransport
    }
}
