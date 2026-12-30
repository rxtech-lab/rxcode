import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test(arguments: [RuntimeProvider.codex, .claude, .acp("gemini"), .acp("antigravity"), .acp("antigravity-acp"), .acp("demo")])
func remoteBrowserLogin(_ provider: RuntimeProvider) async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let key = RuntimeIdentity()
  let other = RuntimeIdentity()
  for device in [key, other] { _ = try await f.runtime.bootstrap(device.id, setup: UUID()) }
  let command: String
  let args: String
  switch provider {
  case .acp("gemini"): (command, args) = ("gemini", "--acp")
  case .acp("antigravity"): (command, args) = ("agy", "login")
  case .acp("antigravity-acp"): (command, args) = ("antigravity", "login")
  case .acp: (command, args) = ("demo", "--acp")
  case .claude: (command, args) = ("claude", "auth login")
  default: (command, args) = ("codex", "login")
  }
  // A local mock provider exercises both terminal and ACP sign-in over a
  // real loopback socket. No request is made to an identity provider.
  let file = try f.client(command, #"""
    test "$*" = "\#(args)" || exit 1
    exec python3 -u -c '
    import json, os, socket, subprocess
    name = "\#(command)"
    acp = name in ("gemini", "demo")
    if acp:
        init = json.loads(input())
        assert init["params"]["clientCapabilities"]["_meta"]["terminal-auth"]
        print(json.dumps({"id":init["id"],"result":{"authMethods":[{"id":"oauth-personal","name":"Google"}]}}))
        auth = json.loads(input())
        assert auth["params"]["methodId"] == "oauth-personal"
    if name == "gemini":
        assert os.getenv("DISPLAY") and not os.getenv("NO_BROWSER")
    server = socket.socket()
    server.bind(("127.0.0.1",0))
    server.settimeout(8)
    server.listen()
    port = server.getsockname()[1]
    path = "/auth/callback" if name == "codex" else "/oauth2callback"
    url = f"https://example.org/login?state=secret&redirect_uri=http://localhost:{port}{path}"
    if name == "demo":
        print(json.dumps({"method":"auth/open","params":{"url":url}}))
    else:
        subprocess.run(["xdg-open",url],check=True,capture_output=True)
    def receive(path, reply):
        conn, _ = server.accept()
        with conn:
            conn.settimeout(3)
            request = conn.makefile("rb").readline().decode()
            assert request == f"GET {path} HTTP/1.1\r\n"
            conn.sendall(reply.encode())
    ok = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
    redirect = f"HTTP/1.1 302 Found\r\nLocation: http://localhost:{port}/success?test=verified\r\n\r\n"
    receive(path+"?code=abc&state=secret",redirect if name == "codex" else ok)
    if name == "codex":
        receive("/success?test=verified",ok)
    if acp:
        print(json.dumps({"id":auth["id"],"result":{}}))
    '
    """#)
  if command == "antigravity" {
    try await f.registerAntigravity(file)
  } else if command == "demo" {
    var config = ClientSettings()
    config.release = .init(name: "Demo", version: "1", executable: file, arguments: [args], environment: [:])
    try await f.runtime.save(config, for: provider)
  }
  #expect(try await f.send(.status, from: key).status?.installed.contains(provider) == true)
  let id = UUID()
  let start = try await f.send(.login(.start(id, provider, account: nil)), from: key)
  #expect(start.error == nil)
  if args == "--acp" {
    let methods = try await f.prompt(id, key) { !$0.methods.isEmpty || $0.finished }
    #expect(methods.methods.first?.id == "oauth-personal")
    _ = try await f.send(.login(.choose(id, method: "oauth-personal", values: [:])), from: key)
  }
  let prompt = try await f.prompt(id, key) { !$0.links.isEmpty || $0.finished }
  let target = try #require(prompt.links.first.flatMap(LoginRedirect.init(authorization:)), "\(prompt.output)")
  let valid = RuntimeCommand.login(.callback(id, path: target.path + "?code=abc&state=secret"))
  #expect(try await f.send(valid, from: other).error != nil)
  let wrong = RuntimeCommand.login(.callback(id, path: target.path + "?code=abc&state=wrong"))
  #expect(try await f.send(wrong, from: key).error != nil)
  let response = try await f.send(valid, from: key)
  #expect(response.error == nil)
  #expect(try await f.send(valid, from: key).error != nil)
  let result = try await f.prompt(id, key) { $0.finished }
  #expect(result.error == nil, "\(result.output)")
  #expect(try await f.send(.status, from: key).status?.clients?.first?.configured == true)
  _ = try await f.send(.login(.cancel(id)), from: key)
  #expect(try !FileManager.default.contentsOfDirectory(atPath: f.root.path).contains { $0.hasPrefix("browser-") })
}

@Test(arguments: [RuntimeProvider.codex, .acp("antigravity"), .acp("antigravity-acp")])
func manualLoginFallback(_ provider: RuntimeProvider) async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let key = RuntimeIdentity()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  let flag = provider == .codex ? "--device-auth" : "--no-browser"
  let file = try f.client(provider == .codex ? "codex" : "agy", "test \"$*\" = \"login \(flag)\"")
  if provider == .acp("antigravity-acp") { try await f.registerAntigravity(file) }
  let id = UUID()
  _ = try await f.send(.login(.start(id, provider, account: nil, manual: true)), from: key)
  #expect(try await f.prompt(id, key) { $0.finished }.error == nil)
}

@Test func legacySignInStarts() throws {
  enum Legacy: Codable, Equatable { case start(UUID, RuntimeProvider, account: UUID?) }
  let id = UUID()
  let old = try JSONEncoder().encode(Legacy.start(id, .codex, account: nil))
  guard case .start(id, .codex, nil, nil) = try JSONDecoder().decode(RuntimeLogin.self, from: old)
  else { Issue.record("Legacy login could not start"); return }
  let current = try JSONEncoder().encode(RuntimeLogin.start(id, .codex, account: nil, manual: true))
  #expect(try JSONDecoder().decode(Legacy.self, from: current) == .start(id, .codex, account: nil))
}

extension Fixture {
  func registerAntigravity(_ file: URL) async throws {
    var config = ClientSettings()
    config.release = .init(name: "Google Antigravity", version: "1.6.2", executable: file,
      arguments: ["acp", "--process-per-session"], environment: [:])
    try await runtime.save(config, for: .acp("antigravity-acp"))
  }
}

@Test func acpLoginErrorReportsStageWithoutProviderSecrets() async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let file = try f.client("demo", """
    \(Fixture.rpcReply)
    read -r init
    rpc_reply "$init" '{"code":-32602,"message":"secret-value"}' error
    """)
  var config = ClientSettings()
  config.release = .init(name: "Demo", version: "1", executable: file, arguments: [], environment: [:])
  let provider = RuntimeProvider.acp("demo")
  try await f.runtime.save(config, for: provider)
  let key = RuntimeIdentity()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  let id = UUID()
  _ = try await f.send(.login(.start(id, provider, account: nil)), from: key)
  let prompt = try await f.prompt(id, key) { $0.finished }
  let error = try #require(prompt.error)
  #expect(error.contains("initialization"))
  #expect(error.contains("-32602"))
  #expect(!error.contains("secret-value"))
  #expect(try await f.send(.status, from: key).status?.clients?.first?.configured == false)
}

#if os(Linux)
/// Run with a verified registry binary and a disposable offline Linux home.
/// Stop at the sign-in page without submitting any credentials.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_ANTIGRAVITY"] != nil))
func antigravityRegistrySignIn() async throws {
  let path = try #require(ProcessInfo.processInfo.environment["RXCODE_TEST_ANTIGRAVITY"])
  let f = try Fixture()
  defer { f.cleanup() }
  try await f.registerAntigravity(URL(fileURLWithPath: path))
  let provider = RuntimeProvider.acp("antigravity-acp")
  let key = RuntimeIdentity()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  _ = try await f.send(.account(provider, .add("Test")), from: key)
  let account = try #require(await f.runtime.settings(provider).active)
  for manual in [false, true] {
    let id = UUID()
    let start = try await f.send(.login(.start(id, provider, account: account, manual: manual)), from: key)
    try #require(start.login?.interactive == true)
    let prompt = try await f.prompt(id, key) {
      $0.finished || (manual ? $0.transcript.contains("Paste the authorization code") : $0.browserURL != nil)
    }
    #expect(!prompt.finished)
    #expect(prompt.links.first?.host == "accounts.google.com")
    if !manual {
      let redirect = try #require(prompt.browserURL.flatMap(LoginRedirect.init(authorization:)))
      #expect(redirect.path == "/auth/callback")
    }
    _ = try await f.send(.login(.cancel(id)), from: key)
  }
  #expect(await f.runtime.arguments(provider) == ["acp", "--process-per-session"])
  #expect(await f.runtime.settings(provider).configured.isEmpty)
}
#endif
