import Foundation
import RuntimeProtocol

struct ClientSettings: Codable {
  var accounts: [RuntimeAccount] = []
  var active: UUID?
  var configured: Set<String> = []
  var methods: [String: String] = [:]
  var release: ClientRelease?
}

struct ClientRelease: Codable, Sendable {
  let name: String
  let version: String
  let executable: URL
  let arguments: [String]
  let environment: [String: String]
}

extension Runtime {
  func settings(_ provider: RuntimeProvider) -> ClientSettings {
    state.clients?[provider.rawValue] ?? ClientSettings()
  }

  func save(_ client: ClientSettings, for provider: RuntimeProvider) throws {
    var next = state
    if next.clients == nil { next.clients = [:] }
    next.clients?[provider.rawValue] = client
    try commit(next)
  }

  // Only these known ACP commands can be discovered outside the registry.
  private static let systemClients: [RuntimeProvider: (command: String, arguments: [String])] = [
    .acp("gemini"): ("gemini", ["--acp"]),
    .acp("antigravity"): ("agy", ["acp"]),
  ]

  func arguments(_ provider: RuntimeProvider) -> [String] {
    settings(provider).release?.arguments ?? Self.systemClients[provider]?.arguments ?? []
  }

  func executable(_ provider: RuntimeProvider) -> URL? {
    if case .acp = provider {
      if let release = settings(provider).release { return release.executable }
      guard let command = Self.systemClients[provider]?.command else { return nil }
      if let providerDirectory {
        let file = providerDirectory.appendingPathComponent(command)
        return FileManager.default.isExecutableFile(atPath: file.path) ? file : nil
      }
      return Workspace.executable(command)
    }
    let local = npmPrefix.appendingPathComponent("bin/" + provider.rawValue)
    if FileManager.default.isExecutableFile(atPath: local.path) { return local }
    return providerDirectory?.appendingPathComponent(provider.rawValue)
      ?? Workspace.executable(provider.rawValue)
  }

  func installedClients() -> [RuntimeClient] {
    let registry = (state.clients ?? [:]).keys.sorted().compactMap(RuntimeProvider.init(rawValue:))
      .filter { $0.npmPackage == nil }
    let system = Self.systemClients.keys.filter { !registry.contains($0) }.sorted { $0.rawValue < $1.rawValue }
    return (RuntimeProvider.allCases + registry + system).compactMap { provider in
      guard let file = executable(provider), FileManager.default.isExecutableFile(atPath: file.path)
      else { return nil }
      let config = settings(provider)
      let key = config.active?.uuidString ?? "default"
      let version = config.release?.version ?? npmVersion(file, provider)
      return RuntimeClient(
        id: provider, name: config.release?.name ?? provider.name,
        version: version, path: file.path,
        accounts: config.accounts, active: config.active,
        configured: config.configured.contains(key),
        canUninstall: config.release.map { releaseFolder($0) != nil }
          ?? (version != nil && isLocalPackage(file, provider)))
    }
  }

  var npmPrefix: URL {
    (providerDirectory ?? FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent(".local")
  }

  private func isLocalPackage(_ file: URL, _ provider: RuntimeProvider) -> Bool {
    guard let name = provider.npmPackage,
      file.path == npmPrefix.appendingPathComponent("bin/" + provider.rawValue).path
    else { return false }
    let prefix = npmPrefix.resolvingSymlinksInPath().path
    return file.resolvingSymlinksInPath().path.hasPrefix(prefix + "/lib/node_modules/" + name + "/")
  }

  /// Only the UUID directory created by installRegistry may be removed.
  func releaseFolder(_ release: ClientRelease) -> URL? {
    let base = root.resolvingSymlinksInPath().appendingPathComponent("clients")
    let prefix = base.path + "/"
    let path = release.executable.resolvingSymlinksInPath().path
    guard path.hasPrefix(prefix),
      let name = path.dropFirst(prefix.count).split(separator: "/").first,
      let id = UUID(uuidString: String(name)), id.uuidString == name
    else { return nil }
    let folder = base.appendingPathComponent(id.uuidString)
    return folder.resolvingSymlinksInPath().path == folder.path ? folder : nil
  }

  private func npmVersion(_ file: URL, _ provider: RuntimeProvider) -> String? {
    struct Package: Decodable {
      let version: String
      let name: String
    }
    guard let name = provider.npmPackage else { return nil }
    let prefix = file.deletingLastPathComponent().deletingLastPathComponent()
    let manifest = prefix.appendingPathComponent("lib/node_modules/\(name)/package.json")
    guard let data = try? Data(contentsOf: manifest),
      let package = try? JSONDecoder().decode(Package.self, from: data),
      package.name == name
    else { return nil }
    return package.version
  }

  func account(_ provider: RuntimeProvider, _ action: RuntimeAccountAction) throws {
    guard executable(provider) != nil else { throw RuntimeFailure("Client is unavailable") }
    var config = settings(provider)
    switch action {
    case .add(let label):
      let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty, name.count <= 64, name.lowercased() != "default",
        !config.accounts.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
      else { throw RuntimeFailure("Choose a unique account name up to 64 characters.") }
      let account = RuntimeAccount(name: name)
      config.accounts.append(account)
      config.active = account.id
    case .select(let id):
      guard id == nil || config.accounts.contains(where: { $0.id == id })
      else { throw RuntimeFailure("Unknown account") }
      config.active = id
    }
    try save(config, for: provider)
  }

  func accountFolder(_ provider: RuntimeProvider, _ account: UUID?) throws -> URL {
    guard RuntimeProvider(rawValue: provider.rawValue) == provider,
      account == nil || settings(provider).accounts.contains(where: { $0.id == account })
    else { throw RuntimeFailure("Unknown account") }
    let folder = root.appendingPathComponent(
      "accounts/\(provider.rawValue)/\(account?.uuidString ?? "default")")
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    return folder
  }

  func environment(_ provider: RuntimeProvider, _ account: UUID?) throws -> [String: String] {
    let folder = try accountFolder(provider, account)
    var env = ProcessInfo.processInfo.environment
    if account != nil {
      // Never fall back to the service user's tokens for a named account.
      env = env.filter {
        ["PATH", "LANG", "LC_ALL", "TERM", "TMPDIR", "SSL_CERT_FILE", "SSL_CERT_DIR"].contains(
          $0.key)
      }
      env["HOME"] = folder.path
      for (key, subpath) in [
        "CODEX_HOME": ".codex", "CLAUDE_CONFIG_DIR": ".claude",
        "XDG_CONFIG_HOME": ".config", "XDG_DATA_HOME": ".local/share",
        "XDG_STATE_HOME": ".local/state", "XDG_CACHE_HOME": ".cache",
      ] {
        let path = folder.appendingPathComponent(subpath)
        try FileManager.default.createDirectory(
          at: path, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        env[key] = path.path
      }
    }
    env.merge(settings(provider).release?.environment ?? [:]) { _, new in new }
    let credentials = folder.appendingPathComponent("credentials.json")
    if FileManager.default.fileExists(atPath: credentials.path) {
      let values = try JSONDecoder().decode(
        [String: String].self, from: Data(contentsOf: credentials))
      env.merge(values) { _, new in new }
    }
    return env
  }
}
