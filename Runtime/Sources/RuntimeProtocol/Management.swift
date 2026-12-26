import Foundation

public struct RuntimeResource: Codable, Identifiable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case skill, mcp }
    public let id: UUID
    public var name: String
    public var kind: Kind
    public var provider: RuntimeProvider
    public var enabled: Bool
    public var content: String
    public init(
        id: UUID = UUID(), name: String, kind: Kind, provider: RuntimeProvider,
        enabled: Bool = true, content: String
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.provider = provider
        self.enabled = enabled
        self.content = content
    }
}
