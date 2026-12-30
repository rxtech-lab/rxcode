import Foundation

/// Optional detail on the existing tool event. A missing outcome means that
/// the provider has not reported one. A label alone never implies success.
public struct RuntimeToolEvent: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let inputJSON: String?
    public let output: String?
    public let failed: Bool?

    public init(id: String, name: String, inputJSON: String? = nil, output: String? = nil, failed: Bool? = nil) {
        self.id = id
        self.name = name
        self.inputJSON = inputJSON
        self.output = output
        self.failed = failed
    }
}
