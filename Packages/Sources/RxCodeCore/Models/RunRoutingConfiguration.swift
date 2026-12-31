import Foundation

public struct RunRoutingConfiguration: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case automatic, environment, custom, disabled
    }

    public var mode: Mode
    public var variable: String
    public var preferredPort: Int?
    public var rewriteHost: Bool
    public var useHTTPS: Bool
    /// A configured identifier lets a service keep its bookmark when its port changes.
    public var serviceIDs: [Int: String]

    public var isValidVariable: Bool {
        variable.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil && variable != "RXCODE_EXECUTION_ID"
    }

    public init(
        mode: Mode = .automatic,
        variable: String = "PORT",
        preferredPort: Int? = nil,
        rewriteHost: Bool = false,
        useHTTPS: Bool = false,
        serviceIDs: [Int: String] = [:]
    ) {
        self.mode = mode
        self.variable = variable
        self.preferredPort = preferredPort
        self.rewriteHost = rewriteHost
        self.useHTTPS = useHTTPS
        self.serviceIDs = serviceIDs
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mode = try fields.decodeIfPresent(Mode.self, forKey: .mode) ?? .automatic
        variable = try fields.decodeIfPresent(String.self, forKey: .variable) ?? "PORT"
        preferredPort = try fields.decodeIfPresent(Int.self, forKey: .preferredPort)
        rewriteHost = try fields.decodeIfPresent(Bool.self, forKey: .rewriteHost) ?? false
        useHTTPS = try fields.decodeIfPresent(Bool.self, forKey: .useHTTPS) ?? false
        serviceIDs = try fields.decodeIfPresent([Int: String].self, forKey: .serviceIDs) ?? [:]
    }
}
