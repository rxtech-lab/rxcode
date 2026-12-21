import Foundation

public enum RunProfileType: String, Codable, Sendable, CaseIterable, Hashable {
    case bash
    case xcode
    case make
    /// Runs a `package.json` / `deno.json` script through a selected package
    /// manager. Named `packageScript` to avoid the `package` access-control
    /// keyword; the rawValue stays `"package"` for backward-compatible
    /// persistence and mobile/Android sync. User-facing label is "Node.js".
    case packageScript = "package"

    /// User-facing label. `packageScript` shows as "Node.js" (the old
    /// "Package" label was too broad); the rest are their capitalized names.
    public var displayName: String {
        switch self {
        case .bash: return "Bash"
        case .xcode: return "Xcode"
        case .make: return "Make"
        case .packageScript: return "Node.js"
        }
    }
}

public struct RunProfile: Identifiable, Codable, Sendable, Hashable {
    public var id: UUID
    public var projectId: UUID
    public var name: String
    public var type: RunProfileType
    public var bash: BashRunConfig
    /// Populated when `type == .xcode`. Optional so existing on-disk profiles
    /// (written before the Xcode type existed) decode cleanly.
    public var xcode: XcodeRunConfig?
    /// Populated when `type == .make`. Optional so existing on-disk profiles
    /// (written before the Make type existed) decode cleanly.
    public var make: MakeRunConfig?
    /// Populated when `type == .packageScript`. Optional so existing on-disk
    /// profiles (written before the Package type existed) decode cleanly.
    public var package: PackageRunConfig?
    public var routing: RunRoutingConfiguration
    public var beforeSteps: [RunStep]
    public var afterSteps: [RunStep]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        projectId: UUID,
        name: String,
        type: RunProfileType = .bash,
        bash: BashRunConfig = BashRunConfig(),
        xcode: XcodeRunConfig? = nil,
        make: MakeRunConfig? = nil,
        package: PackageRunConfig? = nil,
        routing: RunRoutingConfiguration = .init(),
        beforeSteps: [RunStep] = [],
        afterSteps: [RunStep] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.projectId = projectId
        self.name = name
        self.type = type
        self.bash = bash
        self.xcode = xcode
        self.make = make
        self.package = package
        self.routing = routing
        self.beforeSteps = beforeSteps
        self.afterSteps = afterSteps
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        projectId = try fields.decode(UUID.self, forKey: .projectId)
        name = try fields.decode(String.self, forKey: .name)
        type = try fields.decode(RunProfileType.self, forKey: .type)
        bash = try fields.decode(BashRunConfig.self, forKey: .bash)
        xcode = try fields.decodeIfPresent(XcodeRunConfig.self, forKey: .xcode)
        make = try fields.decodeIfPresent(MakeRunConfig.self, forKey: .make)
        package = try fields.decodeIfPresent(PackageRunConfig.self, forKey: .package)
        routing = try fields.decodeIfPresent(RunRoutingConfiguration.self, forKey: .routing) ?? .init()
        beforeSteps = try fields.decode([RunStep].self, forKey: .beforeSteps)
        afterSteps = try fields.decode([RunStep].self, forKey: .afterSteps)
        createdAt = try fields.decode(Date.self, forKey: .createdAt)
        updatedAt = try fields.decode(Date.self, forKey: .updatedAt)
    }
}
