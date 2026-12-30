import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

extension Fixture {
  /// Match the numeric request ID on the compact JSON frames in these fixtures.
  /// Authentication, model selection and restore can each change request ordering.
  static let rpcReply = #"""
  rpc_reply() {
      number=${1#*'"id":'}
      number=${number%%[!0-9]*}
      test -n "$number" || exit 91
      printf '{"id":%s,"%s":%s}\n' "$number" "${3:-result}" "$2"
  }
  """#

  func client(_ name: String, _ body: String) throws -> URL {
    let file = root.appendingPathComponent(name)
    try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    return file
  }

  func prompt(_ id: UUID, _ key: RuntimeIdentity, until ready: (RuntimeLoginPrompt) -> Bool)
    async throws -> RuntimeLoginPrompt
  {
    for _ in 0..<100 {
      let reply = try await send(.login(.poll(id)), from: key)
      guard let value = reply.login else { throw RuntimeFailure(reply.error ?? "Missing login") }
      if ready(value) { return value }
      try await Task.sleep(for: .milliseconds(30))
    }
    throw RuntimeFailure("Timed out waiting for sign-in")
  }
}

@Test(arguments: [RuntimeProvider.codex, .claude, .opencode])
func pairedSignIn(_ provider: RuntimeProvider) async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  _ = try f.client(
    provider.rawValue,
    """
    test -t 0 && test -t 1 || exit 2
    case "$*" in "login"|"auth login") ;; *) exit 3 ;; esac
    "$BROWSER" https://example.org/device
    read -r reply
    test "$reply" = "1234" || exit 4
    echo done > "$HOME/logged-in"
    """)
  let key = RuntimeIdentity()
  let other = RuntimeIdentity()
  let id = UUID()
  for device in [key, other] { _ = try await f.runtime.bootstrap(device.id, setup: UUID()) }
  #expect(try await f.send(.account(provider, .add("Work")), from: key).error == nil)
  let client = try #require(try await f.send(.status, from: key).status?.clients?.first)
  let account = try #require(client.active)
  #expect(
    try await f.send(.login(.start(id, provider, account: account)), from: key).login?.interactive
      == true)
  #expect(try await f.send(.login(.poll(id)), from: other).error != nil)
  #expect(try await f.send(.login(.input(id, Data([13]))), from: other).error != nil)
  _ = try await f.prompt(id, key) { $0.links.first?.absoluteString == "https://example.org/device" }
  _ = try await f.send(.login(.input(id, Data("1234\r".utf8))), from: key)
  let value = try await f.prompt(id, key) { $0.finished }
  #expect(value.error == nil)
  let folder = try await f.runtime.accountFolder(provider, account)
  #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("logged-in").path))
  #expect(try await f.send(.status, from: key).status?.clients?.first?.configured == true)
  _ = try await f.send(.account(provider, .select(nil)), from: key)
  #expect(try await f.send(.status, from: key).status?.clients?.first?.configured == false)
  _ = try await f.send(.grant(key.id, [.status]), from: other)
  #expect(try await f.send(.login(.poll(id)), from: key).error != nil)
  #expect(try await f.send(.status, from: key).status?.clients == nil)
  try await f.runtime.checkIdle()
  let config = try String(contentsOf: f.root.appendingPathComponent("config.json"), encoding: .utf8)
  #expect(!config.contains("example.org/device"))
}

@Test func registryAuthenticationAndResume() async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let provider = RuntimeProvider.acp("demo")
  let file = try f.client(
    "demo",
    """
    test "$1" = "--acp" || exit 2
    \(Fixture.rpcReply)
    read -r init
    rpc_reply "$init" '{"authMethods":[{"id":"token","type":"env_var","varName":"TEST_TOKEN"},{"id":"oauth","name":"Browser"}]}'
    read -r next
    case "$next" in
        *authenticate*) rpc_reply "$next" '{}'; exit 0 ;;
    esac
    test "$TEST_TOKEN" = "private-value" || exit 3
    rpc_reply "$next" '{"sessionId":"demo"}'
    read -r prompt
    rpc_reply "$prompt" '{"stopReason":"end_turn"}'
    """)
  var settings = ClientSettings()
  settings.release = .init(
    name: "Demo", version: "1.0.0", executable: file, arguments: ["--acp"], environment: [:])
  try await f.runtime.save(settings, for: provider)
  let key = RuntimeIdentity()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  _ = try await f.send(.account(provider, .add("Work")), from: key)
  let account = try #require(try await f.send(.status, from: key).status?.clients?.first?.active)
  for method in ["oauth", "token"] {
    let id = UUID()
    _ = try await f.send(.login(.start(id, provider, account: account)), from: key)
    let prompt = try await f.prompt(id, key) { !$0.methods.isEmpty }
    #expect(prompt.methods.map(\.id) == ["token", "oauth"])
    let reply = try await f.send(
      .login(.choose(id, method: method, values: ["TEST_TOKEN": "private-value"])), from: key)
    #expect(reply.error == nil)
    _ = try await f.prompt(id, key) { $0.finished }
    _ = try await f.send(.login(.cancel(id)), from: key)
  }
  let agent = RuntimeAgent(
    id: UUID(), name: "Test", instructions: "", provider: provider, model: nil)
  _ = try await f.send(.saveAgent(agent), from: key)
  let request = RuntimeSubmission(agent: agent.id, provider: provider, prompt: "hello")
  let run = try #require(try await f.send(.submit(request), from: key).runs?.first)
  _ = try await f.wait(run.id, for: .completed)
  _ = try await f.send(.account(provider, .select(nil)), from: key)
  let follow = RuntimeSubmission(
    agent: agent.id, parent: run.id, provider: provider, prompt: "again")
  let child = try #require(try await f.send(.submit(follow), from: key).runs?.first)
  #expect(child.account == account)
  _ = try await f.wait(child.id, for: .completed)
  let restarted = try Runtime(root: f.root, providerDirectory: f.root)
  let client = try #require(try await restarted.execute(.status).status?.clients?.first)
  #expect(client.accounts.first?.id == account)
  #expect(client.active == nil)
  let config = try String(contentsOf: f.root.appendingPathComponent("config.json"), encoding: .utf8)
  #expect(!config.contains("private-value"))
}

@Test func providerWireFormat() throws {
  #expect(try JSONEncoder().encode(RuntimeProvider.codex) == Data("\"codex\"".utf8))
  #expect(RuntimeProvider(rawValue: "acp:../../bad") == nil)
}

@Test func redirectIsBoundToProvider() throws {
  var prompt = RuntimeLoginPrompt()
  prompt.output =
    "\u{1b}[33mhttps://example.org/auth?state=abc&redirect_uri=http%3A%2F%2Flocalhost%3A4545%2Freturn\u{1b}[0m"
  let target = try #require(prompt.links.first.flatMap(LoginRedirect.init(authorization:)))
  #expect(target.port == 4545)
  #expect(target.accepts("/return?code=one&state=abc"))
  #expect(target.accepts("/return?error=access_denied&state=abc"))
  #expect(!target.accepts("/return?code=one&state=abc&state"))
  #expect(!target.accepts("/return?code=one&state=abc&error=bad"))
  #expect(!target.accepts("/other?code=one&state=abc"))
  #expect(!target.accepts("/return?code=one&state=bad"))
  #expect(!target.accepts("/return?code=one&state=abc\r\n"))
}

@Test func registryInstallUsesPublishedRelease() async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let key = RuntimeIdentity()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  let provider = RuntimeProvider.acp("demo")
  _ = try f.client(
    "curl",
    #"""
    while test "$1" != "-o"; do shift; done
    case "$4" in
    https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json)
        echo '{"agents":[{"id":"demo","name":"Demo","version":"1.2.3","distribution":{"npx":{"package":"@example/demo@latest","args":["--acp"],"env":{"DEMO":"1"}}}}]}' > "$2" ;;
    *) exit 1 ;;
    esac
    """#)
  _ = try f.client(
    "npm",
    #"""
    case "$*" in *"@example/demo@1.2.3") ;; *) exit 2 ;; esac
    mkdir -p node_modules/@example/demo
    echo '{"bin":{"demo":"cli.js"}}' > node_modules/@example/demo/package.json
    echo '#!/bin/sh' > node_modules/@example/demo/cli.js
    """#)
  func install(_ version: String) async throws -> RuntimeInstallation {
    let result = try await f.send(.installRegistry(provider, version: version), from: key)
    let job = try #require(result.installation)
    for _ in 0..<150 {
      if let value = try await f.send(.status, from: key).status?.installation, value.id == job.id,
        value.finished
      {
        return value
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw RuntimeFailure("Installation stalled")
  }
  #expect(try await install("1.2.3").error == nil)
  #expect(try await install("2.0.0").error != nil)
  let release = try #require(await f.runtime.settings(provider).release)
  #expect(release.version == "1.2.3")
  #expect(release.arguments == ["--acp"])
  #expect(release.environment == ["DEMO": "1"])
  #expect(try await f.send(.status, from: key).status?.installed.contains(provider) == true)
}

@Test func signInTerminalResize() async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  _ = try f.client("opencode", """
    read -r reply
    stty size
    """)
  let key = RuntimeIdentity()
  let id = UUID()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  _ = try await f.send(.login(.start(id, .opencode, account: nil)), from: key)
  let size = RuntimeTerminalSize(columns: 74, rows: 21)
  let reply = try await f.send(.login(.poll(id, size: size)), from: key)
  #expect(reply.error == nil)
  _ = try await f.send(.login(.input(id, Data([13]))), from: key)
  let result = try await f.prompt(id, key) { $0.finished }
  #expect(result.transcript == "21 74")
  #expect(result.outputByteCount == result.output.utf8.count)
}

@Test func signInPollCompatibility() throws {
  enum Legacy: Codable, Equatable { case poll(UUID) }
  let id = UUID()
  let old = try JSONEncoder().encode(Legacy.poll(id))
  let poll = try JSONDecoder().decode(RuntimeLogin.self, from: old)
  guard case .poll(let session, nil) = poll else { Issue.record("Expected unsized poll"); return }
  #expect(session == id)
  let new = try JSONEncoder().encode(RuntimeLogin.poll(id, size: .init(columns: 80, rows: 24)))
  #expect(try JSONDecoder().decode(Legacy.self, from: new) == .poll(id))
}

@Test func registryUninstallPreservesAccountsAndRejectsExternalPaths() async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let key = RuntimeIdentity()
  let limited = RuntimeIdentity()
  for device in [key, limited] { _ = try await f.runtime.bootstrap(device.id, setup: UUID()) }
  _ = try await f.send(.grant(limited.id, [.status]), from: key)
  let provider = RuntimeProvider.acp("demo")
  let external = try f.client("external", "exit 0")
  let directory = f.root.appendingPathComponent("clients/" + UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  let managed = directory.appendingPathComponent("demo")
  try FileManager.default.copyItem(at: external, to: managed)
  let account = RuntimeAccount(name: "Work")
  var settings = ClientSettings(accounts: [account], active: account.id)
  for file in [external, managed] {
    settings.release = .init(name: "Demo", version: "1.0.0", executable: file, arguments: [], environment: [:])
    try await f.runtime.save(settings, for: provider)
    let info = try #require(try await f.runtime.execute(.status).status?.clients?.first)
    #expect(info.canUninstall == (file == managed))
    #expect(try await f.send(.uninstall(provider), from: limited).error != nil)
    let reply = try await f.send(.uninstall(provider), from: key)
    if file == external { #expect(reply.error != nil) }
    else { #expect(reply.installation?.finished == true) }
  }
  #expect(!FileManager.default.fileExists(atPath: directory.path))
  #expect(FileManager.default.fileExists(atPath: external.path))
  let restarted = try Runtime(root: f.root, providerDirectory: f.root)
  #expect(await restarted.installedClients().isEmpty)
  #expect(await restarted.settings(provider).active == account.id)
}

@Test func uninstallLocalNpmClient() async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let key = RuntimeIdentity()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  _ = try f.client("npm", #"""
    test "$(cd "$(dirname "$4")" && pwd -P)" = "$(pwd -P)" || exit 2
    case "$*" in
    "install --global --prefix "*"/.local "*"@openai/codex@latest")
        mkdir -p .local/bin .local/lib/node_modules/@openai/codex
        echo '{"name":"@openai/codex","version":"1.0.0"}' > .local/lib/node_modules/@openai/codex/package.json
        printf '#!/bin/sh\nwhile read -r line; do :; done\n' > .local/lib/node_modules/@openai/codex/cli.js
        chmod 700 .local/lib/node_modules/@openai/codex/cli.js
        ln -s ../lib/node_modules/@openai/codex/cli.js .local/bin/codex ;;
    "uninstall --global --prefix "*"/.local "*"@openai/codex")
        unlink .local/bin/codex ;;
    *) exit 1 ;;
    esac
    """#)
  func finish(_ command: RuntimeCommand) async throws {
    let job = try #require(try await f.send(command, from: key).installation)
    for _ in 0..<100 {
      if let result = await f.runtime.installation, result.id == job.id, result.finished {
        #expect(result.error == nil)
        return
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw RuntimeFailure("Timed out waiting for npm")
  }
  try await finish(.install(.codex))
  #expect(await f.runtime.installedClients().first?.canUninstall == true)
  let run = try await f.start(try await f.agent(.codex))
  #expect(try await f.send(.uninstall(.codex), from: key).error != nil)
  _ = try await f.send(.interrupt(run), from: key)
  try await finish(.uninstall(.codex))
  #expect(await f.runtime.installedClients().isEmpty)
}

@Test(arguments: ["opencode", "opencode-v2"])
func installOpenCodeFromCurrentRegistry(id: String) throws {
  let f = try Fixture()
  defer { f.cleanup() }
  // No npm, curl or legacy registry entry on this host.
  _ = try f.client("rxcode-service", #"""
    test "$1" = download-client || exit 1
    case "$2" in
    https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json)
        echo '{"agents":[{"id":"opencode","name":"OpenCode","version":"2.6.7","distribution":{"binary":{"linux-aarch64":{"archive":"https://example.org/arm.tar.gz","cmd":"./opencode","args":["acp"]},"linux-x86_64":{"archive":"https://example.org/x64.tar.gz","cmd":"./opencode","args":["acp"]}}}}]}' > "$3" ;;
    https://example.org/*.tar.gz) echo "binary" > "$3" ;;
    *) exit 1 ;;
    esac
    """#)
  _ = try f.client("tar", #"""
    test "$1" = --no-same-owner && test "$2" = -xf && test -f "$3" || exit 1
    echo '#!/bin/sh' > opencode
    """#)
  let folder = f.root.appendingPathComponent("clients/" + UUID().uuidString)
  let release = try ClientRegistry.install(id, version: "2.6.7", in: folder, tools: f.root)
  #expect(release.executable.lastPathComponent == "opencode")
  #expect(FileManager.default.isExecutableFile(atPath: release.executable.path))
  #expect(release.arguments == ["acp"])
}
