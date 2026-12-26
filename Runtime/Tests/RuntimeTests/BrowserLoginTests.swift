import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test(arguments: [RuntimeProvider.codex, .claude, .acp("gemini"), .acp("antigravity"), .acp("demo")])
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
        print(json.dumps({"id":1,"result":{"authMethods":[{"id":"oauth-personal","name":"Google"}]}}))
        assert json.loads(input())["params"]["methodId"] == "oauth-personal"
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
        print(json.dumps({"id":2,"result":{}}))
    '
    """#)
  if command == "demo" {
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

@Test(arguments: [RuntimeProvider.codex, .acp("antigravity")])
func manualLoginFallback(_ provider: RuntimeProvider) async throws {
  let f = try Fixture()
  defer { f.cleanup() }
  let key = RuntimeIdentity()
  _ = try await f.runtime.bootstrap(key.id, setup: UUID())
  let flag = provider == .codex ? "--device-auth" : "--no-browser"
  _ = try f.client(provider == .codex ? "codex" : "agy", "test \"$*\" = \"login \(flag)\"")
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
