import Foundation
import RuntimeProtocol

#if canImport(Glibc)
  import Glibc
#else
  import Darwin
#endif

/// Lifetime and all I/O are isolated to the runtime actor. Only the initiating
/// device can read these prompts. They never enter the run journal.
final class ProviderLogin {
  typealias Object = [String: Any]
  let owner: String
  let provider: RuntimeProvider
  let account: UUID?
  let expires = Date().addingTimeInterval(600)
  let folder: URL
  let executable: URL
  let arguments: [String]
  var environment: [String: String]
  var prompt = RuntimeLoginPrompt()
  var method: String?
  var saved = false
  var suppliedCredentials = false
  private var process: Process?
  private var input: FileHandle?
  private var output: FileHandle?
  private var errors: FileHandle?
  private var buffer = Data()
  private var callback: PreviewStream?
  private var sequence = 0
  private var options: [String: Object] = [:]

  init(
    owner: String, provider: RuntimeProvider, account: UUID?, folder: URL, executable: URL,
    arguments: [String], environment: [String: String]
  ) {
    self.owner = owner
    self.provider = provider
    self.account = account
    self.folder = folder
    self.executable = executable
    self.arguments = arguments
    self.environment = environment
  }

  func start() throws {
    let helper = folder.appendingPathComponent("open-browser")
    try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" >&2\n".utf8).write(to: helper, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    environment["BROWSER"] = helper.path
    environment["TERM"] = "xterm-256color"
    environment["NO_COLOR"] = "1"
    switch provider {
    case .codex: try terminal(executable, ["login", "--device-auth"])
    case .claude: try terminal(executable, ["auth", "login"])
    case .opencode, .acp("opencode"), .acp("opencode-v2"):
      try terminal(executable, ["auth", "login"])
    case .acp("cursor"): try terminal(executable, ["login"])
    case .acp:
      let child = Process()
      child.executableURL = executable
      child.arguments = arguments
      child.currentDirectoryURL = folder
      child.environment = environment
      let stdin = Pipe()
      let stdout = Pipe()
      let stderr = Pipe()
      child.standardInput = stdin
      child.standardOutput = stdout
      child.standardError = stderr
      try child.run()
      process = child
      input = stdin.fileHandleForWriting
      output = stdout.fileHandleForReading
      errors = stderr.fileHandleForReading
      try rpc(1, "initialize", ["protocolVersion": 1, "clientCapabilities": Object()])
    }
  }

  private func terminal(_ file: URL, _ args: [String]) throws {
    stop()
    var master: Int32 = -1
    var slave: Int32 = -1
    var size = winsize(ws_row: 36, ws_col: 512, ws_xpixel: 0, ws_ypixel: 0)
    guard openpty(&master, &slave, nil, nil, &size) == 0 else {
      throw RuntimeFailure("Could not open sign-in terminal")
    }
    var attributes = termios()
    if tcgetattr(slave, &attributes) == 0 {
      attributes.c_lflag &= ~tcflag_t(ECHO)
      _ = tcsetattr(slave, TCSANOW, &attributes)
    }
    let tty = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
    defer { try? tty.close() }
    let host = FileHandle(fileDescriptor: master, closeOnDealloc: true)
    _ = fcntl(master, F_SETFD, FD_CLOEXEC)
    let child = Process()
    child.executableURL = file
    child.arguments = args
    child.environment = environment
    child.currentDirectoryURL = folder
    child.standardInput = tty
    child.standardOutput = tty
    child.standardError = tty
    try child.run()
    process = child
    input = host
    output = host
    prompt.interactive = true
  }

  private func stop() {
    if let process, process.isRunning {
      let pid = process.processIdentifier
      if pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
    }
    process = nil
    input = nil
    output = nil
    errors = nil
  }
  deinit { stop() }

  private func rpc(_ id: Int, _ method: String, _ params: Object) throws {
    let frame: Object = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    try input?.write(contentsOf: JSONSerialization.data(withJSONObject: frame) + Data([10]))
  }

  func send(_ bytes: Data) throws {
    guard prompt.interactive, !prompt.finished, bytes.count <= 4096, let input else {
      throw RuntimeFailure("No interactive prompt")
    }
    try input.write(contentsOf: bytes)
  }

  private func readAvailable(_ handle: FileHandle?) -> Data {
    guard let fd = handle?.fileDescriptor else { return Data() }
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    var bytes = [UInt8](repeating: 0, count: 16384)
    var result = Data()
    while result.count < 262144 {
      let count = read(fd, &bytes, bytes.count)
      guard count > 0 else { break }
      result.append(contentsOf: bytes.prefix(count))
    }
    return result
  }

  private func append(_ bytes: Data) {
    guard !bytes.isEmpty else { return }
    prompt.output = String((prompt.output + String(decoding: bytes, as: UTF8.self)).suffix(32768))
  }

  func redirect(_ path: String) throws {
    guard callback == nil, !prompt.finished,
      let target = prompt.links.compactMap(LoginRedirect.init(authorization:)).first(where: {
        $0.accepts(path)
      })
    else { throw RuntimeFailure("Unexpected browser callback") }
    let stream = try PreviewStream(owner: owner, port: target.port)
    let request =
      "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(target.port)\r\nConnection: close\r\n\r\n"
    guard try stream.exchange(sequence: 0, data: Data(request.utf8)) != nil else {
      throw RuntimeFailure("The sign-in callback is no longer listening.")
    }
    callback = stream
    sequence = 1
  }

  func poll() throws {
    guard !prompt.finished else { return }
    if let callback {
      if try callback.exchange(sequence: sequence, data: Data()) == nil { self.callback = nil }
      sequence += 1
    }
    append(readAvailable(errors))
    let data = readAvailable(output)
    if prompt.interactive {
      append(data)
    } else {
      buffer.append(data)
      guard buffer.count < 1_048_576 else { throw RuntimeFailure("ACP response too large") }
      while let end = buffer.firstIndex(of: 10) {
        let line = Data(buffer[..<end])
        buffer.removeSubrange(...end)
        guard let frame = try? JSONSerialization.jsonObject(with: line) as? Object else { continue }
        if let params = frame["params"] as? Object, let url = params["url"] as? String {
          append(Data((url + "\n").utf8))
        }
        guard frame["method"] == nil, let id = frame["id"] as? Int else { continue }
        guard frame["error"] == nil, let result = frame["result"] as? Object else {
          throw RuntimeFailure("The ACP client rejected sign-in.")
        }
        if id == 1 {
          for option in result["authMethods"] as? [Object] ?? [] { add(option) }
          if prompt.methods.isEmpty {
            throw RuntimeFailure("This client did not advertise a supported ACP sign-in method.")
          }
        } else if id == 2 {
          prompt.finished = true
          stop()
          return
        }
      }
    }
    if let process, let success = Runtime.succeeded(process) {
      append(readAvailable(errors))
      if prompt.interactive { append(readAvailable(output)) }
      prompt.finished = true
      if !prompt.interactive || !success {
        prompt.error = "The provider exited before sign-in completed."
      }
      stop()
    }
  }

  private func add(_ option: Object) {
    guard let id = option["id"] as? String, !id.isEmpty, options[id] == nil else { return }
    var fields: [RuntimeLoginMethod.Field] = []
    switch option["type"] as? String ?? "agent" {
    case "agent", "terminal": break
    case "env_var":
      var vars = option["vars"] as? [Object] ?? []
      if vars.isEmpty, let name = option["varName"] as? String { vars = [["name": name]] }
      for item in vars {
        guard let name = item["name"] as? String,
          name.range(of: #"\A[A-Za-z_][A-Za-z_0-9]*\z"#, options: .regularExpression) != nil,
          !fields.contains(where: { $0.name == name })
        else { return }
        fields.append(
          .init(name: name, label: item["label"] as? String, optional: item["optional"] as? Bool))
      }
      guard !fields.isEmpty else { return }
    default: return
    }
    options[id] = option
    prompt.methods.append(.init(id: id, name: option["name"] as? String ?? id, fields: fields))
  }

  func choose(_ id: String, values: [String: String]) throws {
    guard let choice = prompt.methods.first(where: { $0.id == id }), let option = options[id],
      !prompt.finished
    else { throw RuntimeFailure("Sign-in method unavailable") }
    if !choice.fields.isEmpty {
      var credentials: [String: String] = [:]
      for field in choice.fields {
        if let value = values[field.name], !value.isEmpty {
          credentials[field.name] = value
        } else if field.optional != true {
          throw RuntimeFailure("Enter \(field.label ?? field.name)")
        }
      }
      let file = folder.appendingPathComponent("credentials.json")
      try JSONEncoder().encode(credentials).write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      suppliedCredentials = true
      prompt.finished = true
      stop()
    } else if let hint =
      (option["type"] as? String == "terminal"
        ? option : (option["_meta"] as? Object)?["terminal-auth"] as? Object)
    {
      let command = hint["command"] as? String
      var file = executable
      if let command, command != executable.lastPathComponent {
        guard !command.contains("/"), let resolved = Workspace.executable(command) else {
          throw RuntimeFailure("Sign-in command unavailable")
        }
        file = resolved
      }
      environment.merge(hint["env"] as? [String: String] ?? [:]) { _, value in value }
      try terminal(file, (command == nil ? arguments : []) + (hint["args"] as? [String] ?? []))
    } else {
      method = id
      try rpc(2, "authenticate", ["methodId": id])
    }
    prompt.methods = []
  }
}

extension Runtime {
  func login(_ operation: RuntimeLogin, device: String) throws -> RuntimeLoginPrompt {
    let key: UUID
    switch operation {
    case .start(let id, let provider, let account):
      guard logins.count < 16, logins[id] == nil,
        !logins.values.contains(where: { $0.provider == provider && $0.account == account }),
        let file = executable(provider), settings(provider).active == account
      else {
        throw RuntimeFailure("Account changed or sign-in already active. Refresh and try again.")
      }
      let session = try ProviderLogin(
        owner: device, provider: provider, account: account,
        folder: accountFolder(provider, account), executable: file,
        arguments: settings(provider).release?.arguments ?? [],
        environment: environment(provider, account))
      try session.start()
      logins[id] = session
      Task {
        try? await Task.sleep(for: .seconds(600))
        sweep()
      }
      return session.prompt
    case .callback(let id, _), .input(let id, _), .poll(let id), .choose(let id, _, _),
      .cancel(let id):
      key = id
    }
    guard let session = logins[key], session.owner == device, session.expires > Date() else {
      throw RuntimeFailure("Sign-in expired or unavailable")
    }
    switch operation {
    case .cancel:
      logins[key] = nil
      return session.prompt
    case .callback(_, let path): try session.redirect(path)
    case .input(_, let bytes): try session.send(bytes)
    case .choose(_, let method, let values): try session.choose(method, values: values)
    default: break
    }
    try session.poll()
    if session.prompt.finished, session.prompt.error == nil, !session.saved {
      var config = settings(session.provider)
      let id = session.account?.uuidString ?? "default"
      if !session.suppliedCredentials {
        let file = session.folder.appendingPathComponent("credentials.json")
        if FileManager.default.fileExists(atPath: file.path) {
          try FileManager.default.removeItem(at: file)
        }
      }
      config.configured.insert(id)
      config.methods[id] = session.method
      try save(config, for: session.provider)
      session.saved = true
    }
    return session.prompt
  }
}
