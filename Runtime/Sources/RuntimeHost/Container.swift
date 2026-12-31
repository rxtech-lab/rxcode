import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// One Docker container for one agent process. It sees the project, the selected
/// client and that client's sign-in, all at the same paths as on the server, so
/// sessions continue to work when isolation is switched on or off.
struct Container: Sendable {
    struct Mount: Hashable, Sendable {
        let source: String
        let target: String
        let writable: Bool

        init(_ source: String, at target: String? = nil, writable: Bool = false) {
            self.source = source
            self.target = target ?? source
            self.writable = writable
        }

        /// Docker reads this option as one CSV record.
        var option: String {
            (["type=bind", "source=" + source, "target=" + target] + (writable ? [] : ["readonly"]))
                .map { field in
                    field.contains(where: { ",\"\n".contains($0) })
                        ? "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : field
                }
                .joined(separator: ",")
        }
    }

    /// A Docker installation that is ready to run the image.
    struct Engine: Sendable {
        let docker: URL
        let image: String
        let user: String
    }

    static let label = "app.rxlab.rxcode.runtime"

    let engine: Engine
    var name: String
    let runtime: String
    let home: String
    let mounts: [Mount]

    /// Turns a configured process into the same process inside this container.
    func wrap(_ process: Process) {
        let service = ProcessInfo.processInfo.environment
        let environment = process.environment ?? service
        var arguments = [
            "run", "--rm", "--interactive", "--init", "--pull=never", "--name", name,
            "--label", Self.label + "=" + runtime, "--user", engine.user, "--cap-drop=ALL",
            "--security-opt=no-new-privileges", "--security-opt=label=disable", "--pids-limit=4096",
            "--workdir", process.currentDirectoryURL?.path ?? "/",
        ]
        arguments += mounts.flatMap { ["--mount", $0.option] }
        arguments += ["--env", "HOME=" + home, "--env", "LANG=C.UTF-8"]
        // Only names go on the command line, because other users can read it. Docker
        // takes the values from its own environment.
        arguments += environment.keys.filter(Self.shares).sorted().flatMap { ["--env", $0] }
        arguments += [engine.image, process.executableURL?.path ?? ""] + (process.arguments ?? [])
        process.arguments = arguments
        process.executableURL = engine.docker
        process.environment = environment.filter { Self.shares($0.key) }
            .merging(service.filter { !Self.shares($0.key) }) { _, own in own }
    }

    /// Variables that describe the server rather than the agent stay outside.
    static func shares(_ variable: String) -> Bool {
        ![
            "HOME", "PATH", "PWD", "OLDPWD", "SHLVL", "_", "SHELL", "TMPDIR", "LANG", "XDG_RUNTIME_DIR",
            "DBUS_SESSION_BUS_ADDRESS", "SSH_AUTH_SOCK", "SSL_CERT_FILE", "SSL_CERT_DIR", "INVOCATION_ID",
            "JOURNAL_STREAM", "NOTIFY_SOCKET", "MANAGERPID", "SYSTEMD_EXEC_PID", "MEMORY_PRESSURE_WATCH",
            "MEMORY_PRESSURE_WRITE",
        ].contains(variable)
            && !["DOCKER_", "RXCODE_", "LC_", "LD_"].contains { variable.hasPrefix($0) }
    }

    /// Ending the `docker` command doesn't end the container.
    func remove() {
        let engine = engine
        let name = name
        DispatchQueue.global(qos: .utility).async {
            _ = Self.run(engine.docker, ["rm", "--force", name], limit: 30)
        }
    }

    // MARK: - What the container can see

    /// The files a program needs, without the rest of the folder it is installed in.
    static func program(_ file: URL) -> (path: String, mount: Mount) {
        let path = file.resolvingSymlinksInPath().path
        let parts = path.components(separatedBy: "/")
        guard let index = parts.firstIndex(of: "node_modules"), index + 1 < parts.count else {
            return (path, Mount(path))
        }
        // npm nests the dependencies of a global package. Local ones sit next to each other.
        let isGlobal = index > 0 && parts[index - 1] == "lib"
        let depth = !isGlobal ? 0 : parts[index + 1].hasPrefix("@") ? 2 : 1
        return (path, Mount(parts.prefix(index + depth + 1).joined(separator: "/")))
    }

    /// Where a client keeps its sign-in, settings and sessions, relative to the home folder.
    static func folders(_ provider: RuntimeProvider) -> [String] {
        func standard(_ name: String) -> [String] {
            [".config/", ".local/share/", ".local/state/"].map { $0 + name }
        }
        switch provider {
        case .codex: return [".codex"]
        case .claude: return [".claude", ".claude.json"]
        case .opencode: return standard("opencode")
        case .acp(let id):
            if provider.isAntigravity { return [".antigravity", ".gemini"] }
            var name = id.lowercased()
            while let end = ["-acp", "-cli", "-code", "-agent", "-v2"].first(where: name.hasSuffix) {
                name.removeLast(end.count)
            }
            switch name {
            case "codex": return folders(.codex)
            case "claude": return folders(.claude)
            case "opencode": return folders(.opencode)
            // Not folders of a client.
            case "", "config", "local", "cache", "ssh", "gnupg", "aws", "kube", "docker", "rxcode": return []
            default: return ["." + name] + standard(name)
            }
        }
    }

    /// Creates the places inside a private home folder where Docker attaches the mounts.
    /// Docker would create them as root. An earlier job can have left links in this
    /// folder, so replace any instead of following it out of the folder.
    static func prepare(_ folder: URL, home: String, for mounts: [Mount]) throws {
        let files = FileManager.default
        func type(_ url: URL) -> FileAttributeType? {
            (try? files.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        }
        for mount in mounts where mount.target.hasPrefix(home + "/") {
            let isFolder = type(URL(fileURLWithPath: mount.source)) == .typeDirectory
            let names = mount.target.dropFirst(home.count + 1).split(separator: "/")
            var url = folder
            for (index, name) in names.enumerated() {
                url.appendPathComponent(String(name))
                var existing = type(url)
                if existing == .typeSymbolicLink {
                    try files.removeItem(at: url)
                    existing = nil
                }
                guard existing == nil else { continue }
                if index < names.count - 1 || isFolder {
                    try files.createDirectory(at: url, withIntermediateDirectories: false)
                } else {
                    try Data().write(to: url)
                }
            }
        }
    }

    // MARK: - Docker commands

    /// The output of a successful command. Blocks, so never call it on an actor.
    static func run(_ docker: URL, _ arguments: [String], limit: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = docker
        process.arguments = arguments
        return run(process, limit: limit)
    }

    static func run(_ process: Process, limit: TimeInterval) -> String? {
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        defer {
            try? output.fileHandleForReading.close()
            Runtime.release(process)
        }
        let deadline = Date().addingTimeInterval(limit)
        var data = Data()
        while let part = ModelProbe.read(output.fileHandleForReading.fileDescriptor, until: deadline) {
            data = Data((data + part).suffix(65536))
        }
        while true {
            if let success = Runtime.succeeded(process) {
                return success ? String(decoding: data, as: UTF8.self) : nil
            }
            if Date() > deadline {
                let pid = process.processIdentifier
                if pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
                return nil
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    static func output(_ docker: URL, _ arguments: [String], limit: TimeInterval = 10) async -> String? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                done.resume(returning: run(docker, arguments, limit: limit))
            }
        }
    }
}

extension Runtime {
    var isolation: RuntimeIsolation {
        RuntimeIsolation(
            enabled: state.isolated ?? true, image: state.image ?? RuntimeIsolation.defaultImage, docker: docker)
    }

    func isolate(_ enabled: Bool, image: String?) throws {
        let image = image?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard image.map(RuntimeIsolation.isValid(image:)) ?? true else {
            throw RuntimeFailure("Enter a Docker image name, such as \(RuntimeIsolation.defaultImage).")
        }
        var next = state
        next.isolated = enabled
        if let image { next.image = image == RuntimeIsolation.defaultImage ? nil : image }
        try commit(next)
        // The clients may offer other models, or start for the first time.
        catalogs = [:]
    }

    var dockerCommand: URL? {
        guard let providerDirectory else { return Workspace.executable("docker") }
        let file = providerDirectory.appendingPathComponent("docker")
        return FileManager.default.isExecutableFile(atPath: file.path) ? file : nil
    }

    /// Nil if Docker can't be used. Otherwise its security options, which name rootless mode.
    @discardableResult
    func checkDocker() async -> String? {
        dockerChecked = .now
        guard let command = dockerCommand else {
            docker = .missing
            return nil
        }
        let options = await Container.output(
            command, ["info", "--format", "{{range .SecurityOptions}}{{println .}}{{end}}"])
        docker = options == nil ? .unreachable : .ready
        return options
    }

    /// Keeps the status current without holding it up.
    func refreshDocker() {
        guard dockerChecked.timeIntervalSinceNow < -5 else { return }
        dockerChecked = .now
        Task { await checkDocker() }
    }

    /// Containers outlive a runtime that was killed, and nothing can reach their agents anymore.
    public func removeLeftovers() async {
        let task = leftovers ?? Task { [identity, dockerCommand] in
            guard let dockerCommand,
                let list = await Container.output(
                    dockerCommand,
                    ["ps", "--all", "--quiet", "--filter", "label=\(Container.label)=\(identity.id)"])
            else { return }
            let ids = list.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !ids.isEmpty else { return }
            _ = await Container.output(dockerCommand, ["rm", "--force"] + ids, limit: 60)
        }
        leftovers = task
        await task.value
    }

    /// Checks Docker and downloads the image if it is missing.
    func engine(downloading: () -> Void = {}) async throws -> Container.Engine {
        await removeLeftovers()
        let options = await checkDocker()
        guard let options, let command = dockerCommand else {
            let problem =
                docker == .missing
                ? "Docker isn't installed on this runtime."
                : "Docker isn't running, or this Linux user can't use it."
            throw RuntimeFailure(
                problem + " Jobs run in Docker by default. Set up Docker, or turn off Job Isolation in the runtime's settings.")
        }
        let image = isolation.image
        if await Container.output(command, ["image", "inspect", "--format", "{{.Id}}", image]) == nil {
            downloading()
            let task = downloads[image] ?? Task {
                await Container.output(command, ["pull", "--quiet", image], limit: 1800) != nil
            }
            downloads[image] = task
            let success = await task.value
            downloads[image] = nil
            guard success else {
                throw RuntimeFailure(
                    "Could not download the Docker image \(image). Check its name and the server's network.")
            }
        }
        // Rootless Docker maps its root user to the Linux user that runs it.
        let user = options.contains("name=rootless") ? "0:0" : "\(getuid()):\(getgid())"
        return .init(docker: command, image: image, user: user)
    }

    /// `key` names the private home folder that jobs of one project share.
    func container(
        _ engine: Container.Engine, id: UUID, provider: RuntimeProvider, account: UUID?, directory: URL,
        key: String, workspace: UUID? = nil, programs: [Container.Mount]
    ) throws -> Container {
        let files = FileManager.default
        var mounts = [Container.Mount(directory.path, writable: true)] + programs
        let home: String
        let folder: URL
        if account != nil {
            folder = try accountFolder(provider, account)
            home = folder.path
        } else {
            home = files.homeDirectoryForCurrentUser.path
            folder = root.appendingPathComponent("sandboxes/" + key, isDirectory: true)
            try files.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            mounts += Container.folders(provider).map { .init(home + "/" + $0, writable: true) }
            // The name and email for commits, without Git's stored passwords.
            mounts += [".gitconfig", ".config/git/config", ".config/git/ignore"].map { .init(home + "/" + $0) }
        }
        if let release = settings(provider).release, release.executable.path.hasPrefix(root.path) {
            // Python clients use an interpreter that uv manages.
            mounts.append(.init(files.homeDirectoryForCurrentUser.path + "/.local/share/uv/python"))
        }
        if let workspace { mounts += gitSignIn(workspace) }
        var seen = Set<String>()
        mounts = mounts.filter {
            files.fileExists(atPath: $0.source) && $0.target != home && seen.insert($0.target).inserted
        }
        try Container.prepare(folder, home: home, for: mounts)

        // SSH refuses to run as a user without an entry here.
        let users = folder.appendingPathExtension("passwd")
        let entry =
            engine.user.hasPrefix("0:")
            ? "root:x:0:0:root:\(home):/bin/sh\n"
            : "root:x:0:0:root:/root:/bin/sh\nrxcode:x:\(engine.user)::\(home):/bin/sh\n"
        try Data(entry.utf8).write(to: users, options: .atomic)
        mounts += [.init(folder.path, at: home, writable: true), .init(users.path, at: "/etc/passwd")]
        return Container(
            engine: engine, name: "rxcode-" + id.uuidString.lowercased(), runtime: identity.id, home: home,
            mounts: mounts)
    }

    /// The sign-in RxCode saved for this project only.
    private func gitSignIn(_ workspace: UUID) -> [Container.Mount] {
        let store = root.appendingPathComponent("git", isDirectory: true)
        let hosts = (try? FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)) ?? []
        // GitHub jobs receive only their validated client directory, never the
        // host grant or a legacy token left over from a different origin.
        let github = Data("https://github.com".utf8).runtimeDigest
        var files = hosts.filter { $0.lastPathComponent != github && !$0.lastPathComponent.hasPrefix("github-") }
            .map { $0.appendingPathComponent(workspace.uuidString) }
        if FileManager.default.fileExists(atPath: GitCloner.marker(workspace, in: store).path) {
            files.append(store.appendingPathComponent("id_ed25519"))
        }
        return files.map { .init($0.path) }
    }

    /// A client from the ACP registry needs its whole folder. Others need only themselves.
    func program(_ executable: URL) -> (path: String, mount: Container.Mount) {
        var program = Container.program(executable)
        let clients = root.appendingPathComponent("clients").resolvingSymlinksInPath().path + "/"
        if program.path.hasPrefix(clients) {
            let release = program.path.dropFirst(clients.count).prefix { $0 != "/" }
            program.mount = .init(clients + release)
        }
        return program
    }

    /// An MCP server runs next to the agent, so its program must exist in the container.
    /// The image provides system commands. Others are shared, like paths in the arguments.
    static func contained(_ resource: RuntimeResource) -> (RuntimeResource, [Container.Mount]) {
        guard resource.kind == .mcp, (resource.mcpTransport ?? .stdio) == .stdio else { return (resource, []) }
        var lines = resource.content.components(separatedBy: "\n")
        let command = URL(fileURLWithPath: lines[0])
        var mounts = [Container.Mount]()
        if ["/bin", "/usr/bin", "/usr/local/bin"].contains(command.deletingLastPathComponent().path) {
            lines[0] = command.lastPathComponent
        } else {
            let program = Container.program(command)
            lines[0] = program.path
            mounts.append(program.mount)
        }
        // A marketplace command must not grant itself access to host files via arguments.
        if resource.marketplaceSlug == nil {
            mounts += lines.dropFirst().filter { $0.hasPrefix("/") && $0 != "/" }.map { Container.Mount($0) }
        }
        var resource = resource
        resource.content = lines.joined(separator: "\n")
        return (resource, mounts)
    }
}
