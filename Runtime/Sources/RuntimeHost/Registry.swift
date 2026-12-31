import Foundation
import RuntimeProtocol

/// Resolve on Linux. The paired device supplies only an ID and the release it
/// showed the user, never an executable, URL, environment or install script.
struct ClientRegistry: Decodable {
  struct Source: Decodable {
    let archive: String?
    let cmd: String?
    let package: String?
    let args: [String]?
    let env: [String: String]?
  }
  struct Distribution: Decodable {
    let binary: [String: Source]?
    let npx: Source?
    let uvx: Source?
  }
  struct Entry: Decodable {
    let id: String
    let name: String
    let version: String
    let distribution: Distribution
  }
  let agents: [Entry]

  static func install(_ id: String, version: String, in folder: URL, tools: URL? = nil,
                      progress: (RuntimeInstallation.Progress) -> Void = { _ in }) throws
    -> ClientRelease
  {
    let files = FileManager.default
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    func run(_ tool: String, _ arguments: [String], path: URL? = nil, environment: [String: String] = [:],
             download: URL? = nil) throws {
      guard let executable = path ?? tools?.appendingPathComponent(tool) ?? Workspace.executable(tool)
      else { throw RuntimeFailure("Install \(tool) on the runtime first.") }
      let process = Process()
      process.currentDirectoryURL = folder
      process.executableURL = executable
      process.arguments = arguments
      process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in
        value
      }
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      let monitor = download != nil || tool == "npm" || tool == "uv"
        ? InstallMonitor(process, download: download) : nil
      try process.run()
      defer { Runtime.release(process) }
      if let monitor { progress(monitor.progress) }
      let deadline = Date().addingTimeInterval(240)
      var result = Runtime.succeeded(process)
      while result == nil {
        if Date() >= deadline {
          process.terminate()
          throw RuntimeFailure("\(tool) timed out on the runtime.")
        }
        Thread.sleep(forTimeInterval: 0.15)
        if let monitor {
          let previous = monitor.progress
          let current = monitor.poll()
          if current != previous { progress(current) }
        }
        result = Runtime.succeeded(process)
      }
      guard result == true else { throw RuntimeFailure("\(tool) failed while installing \(id).") }
    }
    func download(_ url: String, _ file: URL, track: Bool = false) throws {
      // The adapter ships alongside the Swift worker. Standalone builds may only have curl.
      let bin = tools ?? Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
      if let adapter = bin?.appendingPathComponent("rxcode-service"),
        files.isExecutableFile(atPath: adapter.path)
      {
        try run("Registry download", ["download-client", url, file.path], path: adapter,
                download: track ? file : nil)
      } else {
        try run(
          "curl", ["-q", "-fsSL", "--proto", "=https", "--max-time", "210", "--dump-header", "-",
                   "-o", file.path, "--", url], download: track ? file : nil)
      }
    }
    let catalog = folder.appendingPathComponent("registry.json")
    try download(
      "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json", catalog)
    let registry = try JSONDecoder().decode(Self.self, from: Data(contentsOf: catalog))
    try files.removeItem(at: catalog)
    // The legacy OpenCode ID shares the current binary. Keep the saved account ID.
    let ids = id == "opencode-v2" ? ["opencode", id] : [id]
    guard let entry = ids.compactMap({ candidate in
      registry.agents.first { $0.id == candidate && $0.version == version }
    }).first,
      version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+[-+.a-zA-Z0-9]*\z"#, options: .regularExpression)
        != nil
    else { throw RuntimeFailure("Registry release changed. Refresh and try again.") }
    #if arch(arm64)
      let platform = "linux-aarch64"
    #else
      let platform = "linux-x86_64"
    #endif
    let source: Source
    let executable: URL
    let dist = entry.distribution
    let invalid = RuntimeFailure("No compatible Linux distribution for \(entry.name).")
    if let binary = dist.binary?[platform], let archive = binary.archive, let command = binary.cmd {
      source = binary
      guard command.hasPrefix("./"), !command.split(separator: "/").contains("..") else {
        throw invalid
      }
      executable = folder.appendingPathComponent(command).standardizedFileURL
      let file = folder.appendingPathComponent("download")
      try download(archive, file, track: true)
      if archive.hasSuffix(".zip") {
        progress(.init(.extracting))
        try run("unzip", ["-q", file.path])
      } else if archive.contains(".tar.") || archive.hasSuffix(".tgz") {
        progress(.init(.extracting))
        try run("tar", ["--no-same-owner", "-xf", file.path])
      } else {
        progress(.init(.installing))
        try files.moveItem(at: file, to: executable)
      }
      if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
    } else if let npm = dist.npx, let package = npm.package {
      source = npm
      let name = package.dropFirst().lastIndex(of: "@").map { String(package[..<$0]) } ?? package
      guard
        name.range(
          of: #"\A(?:@[a-zA-Z0-9_][\w.-]*/)?[a-zA-Z0-9][\w.-]*\z"#, options: .regularExpression)
          != nil
      else { throw invalid }
      try run(
        "npm",
        [
          "install", "--no-audit", "--no-fund", "--loglevel=info", "--prefix", folder.path,
          "--registry=https://registry.npmjs.org", name + "@" + version,
        ])
      let module = folder.appendingPathComponent("node_modules/" + name)
      let json =
        try JSONSerialization.jsonObject(
          with: Data(contentsOf: module.appendingPathComponent("package.json"))) as? [String: Any]
      let bins = json?["bin"] as? [String: String]
      guard
        let command = json?["bin"] as? String ?? bins?[module.lastPathComponent]
          ?? (bins?.count == 1 ? bins?.values.first : nil)
      else { throw invalid }
      executable = module.appendingPathComponent(command)
    } else if let python = dist.uvx, let package = python.package {
      source = python
      let name = String(package.prefix { $0 != "@" && $0 != "=" })
      guard name.range(of: #"\A[a-zA-Z0-9][\w.-]*\z"#, options: .regularExpression) != nil else {
        throw invalid
      }
      try run(
        "uv", ["tool", "install", name + "==" + version],
        environment: [
          "UV_TOOL_DIR": folder.appendingPathComponent("tools").path,
          "UV_TOOL_BIN_DIR": folder.appendingPathComponent("bin").path,
          // The server's own Python doesn't exist in a job's container.
          "UV_PYTHON_PREFERENCE": "only-managed",
        ])
      executable = folder.appendingPathComponent("bin/" + name)
    } else {
      throw invalid
    }
    progress(.init(.verifying))
    let path = executable.resolvingSymlinksInPath().path
    guard path.hasPrefix(folder.resolvingSymlinksInPath().path + "/"),
      try files.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
    else { throw invalid }
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    return ClientRelease(
      name: entry.id == "opencode" ? RuntimeProvider.acp(id).name : entry.name,
      version: version, executable: executable,
      arguments: source.args ?? [], environment: source.env ?? [:])
  }
}

extension Runtime {
  func installRegistry(_ provider: RuntimeProvider, version: String) throws -> RuntimeInstallation {
    guard case .acp(let id) = provider, !installing, version.count < 100 else {
      throw RuntimeFailure("Invalid or busy installation")
    }
    var job = RuntimeInstallation(provider: provider)
    job.progress = .init(.resolving)
    installation = job
    let folder = root.appendingPathComponent("clients/" + job.id.uuidString)
    let tools = providerDirectory
    Task {
      do {
        let (updates, channel) = AsyncStream<RuntimeInstallation.Progress>.makeStream()
        let worker = Task.detached {
          defer { channel.finish() }
          return try ClientRegistry.install(id, version: version, in: folder, tools: tools) {
            channel.yield($0)
          }
        }
        for await update in updates { installation?.progress = update }
        let release = try await worker.value
        var config = settings(provider)
        config.release = release
        try save(config, for: provider)
      } catch {
        try? FileManager.default.removeItem(at: folder)
        installation?.error =
          (error as? RuntimeFailure)?.message ?? "Could not install the registry release."
      }
      installation?.progress = nil
      installation?.finished = true
    }
    return job
  }
}
