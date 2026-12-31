import Foundation

/// Built-in IDs retain their original wire representation. Registry IDs never
/// double as executable names or file paths.
public enum RuntimeProvider: RawRepresentable, CaseIterable, Codable, Sendable, Hashable {
  case codex, claude, opencode
  case acp(String)
  public static let allCases: [Self] = [.codex, .claude, .opencode]

  public init?(rawValue: String) {
    switch rawValue {
    case "codex": self = .codex
    case "claude": self = .claude
    case "opencode": self = .opencode
    default:
      guard
        rawValue.range(
          of: #"\Aacp:[a-zA-Z0-9_][a-zA-Z0-9._-]{0,99}\z"#, options: .regularExpression) != nil
      else { return nil }
      self = .acp(String(rawValue.dropFirst(4)))
    }
  }
  public var rawValue: String {
    switch self {
    case .codex: "codex"
    case .claude: "claude"
    case .opencode: "opencode"
    case .acp(let id): "acp:" + id
    }
  }
  /// The registry uses a distinct ID for the same CLI. Preserve the ID for
  /// account storage and use the native login command for all three aliases.
  public var isAntigravity: Bool {
    switch self {
    case .acp("antigravity-acp"), .acp("antigravity"), .acp("agy"): true
    default: false
    }
  }

  public var name: String {
    switch self {
    case .codex: "Codex"
    case .claude: "Claude Code"
    case .opencode: "OpenCode (ACP)"
    case .acp("opencode"), .acp("opencode-v2"): "OpenCode 2"
    case .acp("gemini"), .acp("gemini-cli"): "Gemini CLI"
    case .acp("antigravity-acp"): "Google Antigravity"
    case .acp("antigravity"), .acp("agy"): "Antigravity CLI"
    case .acp(let id): id
    }
  }
  public var npmPackage: String? {
    switch self {
    case .codex: "@openai/codex"
    case .claude: "@anthropic-ai/claude-code"
    case .opencode: "opencode-ai"
    case .acp: nil
    }
  }
}

public struct RuntimeAccount: Codable, Sendable, Identifiable, Equatable {
  public let id: UUID
  public let name: String
  public init(id: UUID = UUID(), name: String) {
    self.id = id
    self.name = name
  }
}

public struct RuntimeClient: Codable, Sendable, Identifiable {
  public let id: RuntimeProvider
  public let name: String
  public let version: String?
  public let path: String
  public var accounts: [RuntimeAccount]
  public var active: UUID?
  public var configured: Bool
  /// Nil on older runtimes that do not support removal.
  public var canUninstall: Bool?
  public init(
    id: RuntimeProvider, name: String, version: String?, path: String,
    accounts: [RuntimeAccount] = [], active: UUID? = nil, configured: Bool = false, canUninstall: Bool? = nil
  ) {
    self.id = id
    self.name = name
    self.version = version
    self.path = path
    self.accounts = accounts
    self.active = active
    self.configured = configured
    self.canUninstall = canUninstall
  }
}

public struct RuntimeModel: Codable, Sendable, Identifiable, Equatable {
  public let id: String
  public let name: String
  /// The provider or subscription the client lists this model under, if it says so.
  public let group: String?
  public init(id: String, name: String, group: String? = nil) {
    self.id = id
    self.name = name
    self.group = group
  }
}

public struct RuntimeModelCatalog: Codable, Sendable, Equatable {
  public let provider: RuntimeProvider
  public let models: [RuntimeModel]
  /// The runtime is still asking the client. Request the status again for the result.
  public let loading: Bool
  /// The client requested sign-in in the job environment. Older hosts omit this field.
  public let requiresSignIn: Bool?
  public init(provider: RuntimeProvider, models: [RuntimeModel], loading: Bool = false, requiresSignIn: Bool? = nil) {
    self.provider = provider
    self.models = models
    self.loading = loading
    self.requiresSignIn = requiresSignIn
  }
}

public struct RuntimeGitCredential: Codable, Sendable, Equatable {
  public let username: String
  public let password: String
  /// Only a Flowcy GitHub App sign-in has a repository grant. Never include it in a run or a reply.
  public let appGrant: String?
  public let expiresAt: TimeInterval?
  public init(username: String, password: String, appGrant: String? = nil, expiresAt: TimeInterval? = nil) {
    self.username = username
    self.password = password
    self.appGrant = appGrant
    self.expiresAt = expiresAt
  }
}

public enum RuntimeGitHubMethod: String, Codable, Sendable {
  case automatic, personalToken, flowcyApp
}

public enum RuntimeGitHub {
  /// Only accept an unambiguous github.com HTTPS URL when handing out a credential.
  public static func repository(_ address: String) -> String? {
    let address = address.lowercased()
    guard let match = address.wholeMatch(of: /https:\/\/github\.com(?::443)?\/([a-z0-9-]{1,100})\/([a-z0-9_.-]{1,104})\/?/) else { return nil }
    var name = String(match.2)
    if name.hasSuffix(".git") { name.removeLast(4) }
    guard !["", ".", ".."].contains(name), name.count <= 100 else { return nil }
    return "\(match.1)/\(name)"
  }
}

/// What a Git host needs before the runtime can clone from it.
public struct RuntimeGitAccess: Codable, Sendable, Hashable {
  public let host: String
  /// The runtime's own key, to add to an account on the host. Only for SSH.
  public let publicKey: String?
  public let usesSSH: Bool
  public init(host: String, publicKey: String? = nil, usesSSH: Bool) {
    self.host = host
    self.publicKey = publicKey
    self.usesSSH = usesSSH
  }
}

public enum RuntimeAccountAction: Codable, Sendable {
  case add(String)
  case select(UUID?)
}

public struct RuntimeLoginMethod: Codable, Sendable, Identifiable {
  public struct Field: Codable, Sendable {
    public let name: String
    public let label: String?
    public let optional: Bool?
    public init(name: String, label: String? = nil, optional: Bool? = nil) {
      self.name = name
      self.label = label
      self.optional = optional
    }
  }
  public let id: String
  public let name: String
  public let fields: [Field]
  public init(id: String, name: String, fields: [Field] = []) {
    self.id = id
    self.name = name
    self.fields = fields
  }
}

public struct RuntimeTerminalSize: Codable, Sendable, Equatable {
  public let columns: UInt16
  public let rows: UInt16
  public init(columns: Int, rows: Int) {
    self.columns = UInt16(clamping: columns)
    self.rows = UInt16(clamping: rows)
  }
}

public enum RuntimeLogin: Codable, Sendable {
  case start(UUID, RuntimeProvider, account: UUID?, manual: Bool? = nil)
  case poll(UUID, size: RuntimeTerminalSize? = nil)
  case choose(UUID, method: String, values: [String: String])
  case input(UUID, Data)
  case callback(UUID, path: String)
  case cancel(UUID)
}

public struct RuntimeLoginPrompt: Codable, Sendable {
  public var output = ""
  public var browserURL: URL?
  /// Cumulative UTF-8 length, including text evicted from the rolling output window.
  public var outputByteCount: Int?
  public var methods: [RuntimeLoginMethod] = []
  public var interactive = false
  public var finished = false
  public var error: String?
  public init() {}
}
