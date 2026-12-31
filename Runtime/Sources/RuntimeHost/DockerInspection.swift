import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// Bounded, off-actor subprocess runner for host infrastructure CLIs (docker, kubectl, helm).
enum InfrastructureProcess {
    struct Output: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
    }

    static func resolve(_ name: String, providerDirectory: URL?) -> URL? {
        if let providerDirectory {
            let file = providerDirectory.appendingPathComponent(name)
            return FileManager.default.isExecutableFile(atPath: file.path) ? file : nil
        }
        if let found = Workspace.executable(name) { return found }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fallbacks = [
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/snap/bin",
            "/opt/homebrew/bin",
            home + "/.local/bin",
        ]
        for dir in fallbacks {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 20,
        maxStdoutBytes: Int = 4_194_304,
        combineStderr: Bool = false
    ) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = runSync(
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    timeout: timeout,
                    maxStdoutBytes: maxStdoutBytes,
                    combineStderr: combineStderr
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func runSync(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        timeout: TimeInterval,
        maxStdoutBytes: Int,
        combineStderr: Bool
    ) -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let stdoutPipe = Pipe()
        let stderrPipe = combineStderr ? nil : Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe ?? stdoutPipe
        do {
            try process.run()
        } catch {
            return Output(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)
        }
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe?.fileHandleForWriting.close()
        defer {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe?.fileHandleForReading.close()
            Runtime.release(process)
        }

        final class LockedData: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ data: Data) {
                lock.lock()
                value = data
                lock.unlock()
            }
            func get() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let deadline = Date().addingTimeInterval(timeout)
        let stderrGroup = DispatchGroup()
        let stderrBox = LockedData()
        if let stderrPipe {
            stderrGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { stderrGroup.leave() }
                var collected = Data()
                while let chunk = ModelProbe.read(stderrPipe.fileHandleForReading.fileDescriptor, until: deadline) {
                    if collected.count < 65_536 {
                        let remaining = 65_536 - collected.count
                        collected.append(chunk.prefix(remaining))
                    }
                }
                stderrBox.set(collected)
            }
        }

        var stdoutData = Data()
        while let chunk = ModelProbe.read(stdoutPipe.fileHandleForReading.fileDescriptor, until: deadline) {
            stdoutData.append(chunk)
            if stdoutData.count > maxStdoutBytes {
                if combineStderr {
                    stdoutData = Data(stdoutData.suffix(maxStdoutBytes))
                } else {
                    stdoutData = Data(stdoutData.prefix(maxStdoutBytes))
                    break
                }
            }
        }

        var timedOut = false
        var exitCode: Int32 = -1
        while true {
            if !process.isRunning {
                exitCode = process.terminationStatus
                break
            }
            if Date() > deadline {
                timedOut = true
                let pid = process.processIdentifier
                if pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
                exitCode = -1
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        stderrGroup.wait()
        let finalStderr = stderrBox.get()
        return Output(
            exitCode: exitCode,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: finalStderr, as: UTF8.self),
            timedOut: timedOut
        )
    }
}

/// Safe Docker inspection and validated lifecycle execution on the runtime host.
enum DockerInspection {
    static func execute(_ command: RuntimeDockerCommand, docker: URL?) async throws -> RuntimeDockerReply {
        switch command {
        case .status:
            return await status(docker: docker)
        case .inventory:
            guard let docker else { throw RuntimeFailure("Docker isn't installed on this runtime.") }
            return try await inventory(docker: docker)
        case .stats:
            guard let docker else { throw RuntimeFailure("Docker isn't installed on this runtime.") }
            return try await stats(docker: docker)
        case .logs(let containerID, let tail):
            guard let docker else { throw RuntimeFailure("Docker isn't installed on this runtime.") }
            return try await logs(docker: docker, containerID: containerID, tail: tail)
        case .action(let action):
            guard let docker else { throw RuntimeFailure("Docker isn't installed on this runtime.") }
            try await perform(docker: docker, action: action)
            return RuntimeDockerReply()
        }
    }

    private static func status(docker: URL?) async -> RuntimeDockerReply {
        guard let docker else {
            return RuntimeDockerReply(status: RuntimeDockerStatus(
                installed: false,
                running: false,
                error: "Docker isn't installed on this runtime."
            ))
        }
        async let clientResult = InfrastructureProcess.run(
            executable: docker,
            arguments: ["version", "--format", "{{.Client.Version}}"],
            timeout: 10
        )
        async let infoResult = InfrastructureProcess.run(
            executable: docker,
            arguments: ["info", "--format", "{{json .}}"],
            timeout: 10
        )
        let (clientOut, infoOut) = await (clientResult, infoResult)
        var clientVersion = clientOut.exitCode == 0
            ? clientOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        if clientVersion?.isEmpty == true { clientVersion = nil }
        if clientVersion == nil {
            let fallback = await InfrastructureProcess.run(executable: docker, arguments: ["--version"], timeout: 5)
            if fallback.exitCode == 0 {
                // e.g. "Docker version 27.3.1, build ce12230"
                let parts = fallback.stdout.split(whereSeparator: \.isWhitespace)
                if parts.count >= 3 {
                    clientVersion = String(parts[2]).trimmingCharacters(in: CharacterSet(charactersIn: ","))
                }
            }
        }
        guard infoOut.exitCode == 0 else {
            return RuntimeDockerReply(status: RuntimeDockerStatus(
                installed: true,
                running: false,
                clientVersion: clientVersion,
                error: "Docker isn't running, or this Linux user cannot access the Docker daemon."
            ))
        }
        struct Info: Decodable {
            let ServerVersion: String?
            let OperatingSystem: String?
            let Architecture: String?
            let NCPU: Int?
            let MemTotal: Int64?
        }
        let info = try? JSONDecoder().decode(Info.self, from: Data(infoOut.stdout.utf8))
        return RuntimeDockerReply(status: RuntimeDockerStatus(
            installed: true,
            running: true,
            clientVersion: clientVersion,
            serverVersion: info?.ServerVersion,
            operatingSystem: info?.OperatingSystem,
            architecture: info?.Architecture,
            cpus: info?.NCPU,
            memoryBytes: info?.MemTotal
        ))
    }

    private struct ContainerRow: Decodable {
        let id: String
        let name: String
        let image: String
        let state: String
        let status: String
        let ports: String
        let createdAt: String?
    }

    private struct ContainerInspect: Decodable {
        struct Mount: Decodable {
            let `Type`: String?
            let Name: String?
            let Source: String?
            let Destination: String?
            let RW: Bool?
        }
        struct NetworkSettings: Decodable {
            struct Endpoint: Decodable {
                let IPAddress: String?
                let GlobalIPv6Address: String?
            }
            let Networks: [String: Endpoint]?
        }
        let Id: String?
        let Image: String?
        let Created: String?
        let Mounts: [Mount]?
        let NetworkSettings: NetworkSettings?
    }

    private struct ImageRow: Decodable {
        let id: String
        let repository: String
        let tag: String
        let digest: String
        let size: String?
    }

    private struct VolumeRow: Decodable {
        let name: String
        let driver: String?
        let mountpoint: String?
    }

    private static func inventory(docker: URL) async throws -> RuntimeDockerReply {
        let psFormat = #"{"id":{{json .ID}},"name":{{json .Names}},"image":{{json .Image}},"state":{{json .State}},"status":{{json .Status}},"ports":{{json .Ports}},"createdAt":{{json .CreatedAt}}}"#
        let imgFormat = #"{"id":{{json .ID}},"repository":{{json .Repository}},"tag":{{json .Tag}},"digest":{{json .Digest}},"size":{{json .Size}}}"#
        let volFormat = #"{"name":{{json .Name}},"driver":{{json .Driver}},"mountpoint":{{json .Mountpoint}}}"#

        async let psResult = InfrastructureProcess.run(
            executable: docker,
            arguments: ["container", "ls", "--all", "--no-trunc", "--format", psFormat],
            timeout: 15
        )
        async let imgResult = InfrastructureProcess.run(
            executable: docker,
            arguments: ["image", "ls", "--digests", "--no-trunc", "--format", imgFormat],
            timeout: 15
        )
        async let volResult = InfrastructureProcess.run(
            executable: docker,
            arguments: ["volume", "ls", "--format", volFormat],
            timeout: 15
        )

        let (psOut, imgOut, volOut) = await (psResult, imgResult, volResult)
        guard psOut.exitCode == 0 else {
            throw RuntimeFailure(dockerFailure(psOut))
        }
        guard imgOut.exitCode == 0 else {
            throw RuntimeFailure(dockerFailure(imgOut))
        }

        let decoder = JSONDecoder()
        let rows = try decodeLines(ContainerRow.self, from: psOut.stdout, decoder: decoder)
        let imageRows = try decodeLines(ImageRow.self, from: imgOut.stdout, decoder: decoder)

        // Inspect only safe mount/network/imageID fields — never env, cmd, entrypoint, or host secrets.
        var inspectByID: [String: ContainerInspect] = [:]
        let ids = rows.map(\.id).filter(validContainerID)
        if !ids.isEmpty {
            let inspectOut = await InfrastructureProcess.run(
                executable: docker,
                arguments: ["container", "inspect"] + ids,
                timeout: 15
            )
            if inspectOut.exitCode == 0,
               let details = try? decoder.decode([ContainerInspect].self, from: Data(inspectOut.stdout.utf8)) {
                for detail in details {
                    if let id = detail.Id { inspectByID[id] = detail }
                }
            }
        }

        let containers = rows.map { row -> RuntimeDockerContainer in
            let detail = inspectByID[row.id]
            let mounts = (detail?.Mounts ?? []).compactMap { mount -> RuntimeDockerMount? in
                guard let destination = mount.Destination else { return nil }
                let kind: String
                switch mount.Type?.lowercased() {
                case "volume": kind = "Named volume"
                case "bind": kind = "Bind mount"
                case "tmpfs": kind = "Temporary"
                default: kind = mount.Type ?? "Mount"
                }
                let source = (mount.Type?.lowercased() == "volume" ? mount.Name : nil) ?? mount.Source ?? ""
                return RuntimeDockerMount(
                    kind: kind,
                    source: source,
                    destination: destination,
                    readOnly: mount.RW == false
                )
            }
            let networks = (detail?.NetworkSettings?.Networks ?? [:]).keys.sorted().map { name -> String in
                let endpoint = detail?.NetworkSettings?.Networks?[name]
                return [name, endpoint?.IPAddress, endpoint?.GlobalIPv6Address]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: "  ·  ")
            }
            return RuntimeDockerContainer(
                id: row.id,
                name: row.name,
                image: row.image,
                imageID: detail?.Image ?? "",
                state: row.state.lowercased(),
                statusText: row.status,
                ports: row.ports,
                createdAt: detail?.Created ?? row.createdAt,
                mounts: mounts,
                networks: networks
            )
        }

        let images = imageRows.map { row in
            RuntimeDockerImage(
                id: row.id,
                repository: row.repository,
                tag: row.tag,
                digest: row.digest == "<none>" ? row.id : row.digest,
                size: row.size
            )
        }

        var volumes: [RuntimeDockerVolume] = []
        var volumeError: String?
        if volOut.exitCode == 0 {
            do {
                let volRows = try decodeLines(VolumeRow.self, from: volOut.stdout, decoder: decoder)
                volumes = volRows.map {
                    RuntimeDockerVolume(name: $0.name, driver: $0.driver, mountpoint: $0.mountpoint)
                }
            } catch {
                volumeError = "Could not parse Docker volumes."
            }
        } else {
            volumeError = dockerFailure(volOut)
        }

        return RuntimeDockerReply(
            containers: containers,
            images: images,
            volumes: volumes,
            volumeError: volumeError
        )
    }

    private struct StatsRow: Decodable {
        let id: String
        let cpu: String
        let memory: String
        let network: String
        let disk: String
        let pids: String
    }

    private static func stats(docker: URL) async throws -> RuntimeDockerReply {
        let format = #"{"id":{{json .ID}},"cpu":{{json .CPUPerc}},"memory":{{json .MemUsage}},"network":{{json .NetIO}},"disk":{{json .BlockIO}},"pids":{{json .PIDs}}}"#
        let out = await InfrastructureProcess.run(
            executable: docker,
            arguments: ["container", "stats", "--no-stream", "--no-trunc", "--format", format],
            timeout: 20
        )
        guard out.exitCode == 0 else {
            throw RuntimeFailure(dockerFailure(out))
        }
        let rows = try decodeLines(StatsRow.self, from: out.stdout, decoder: JSONDecoder())
        let parsed = rows.map { row -> RuntimeDockerStats in
            let cpu = Double(row.cpu.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) ?? 0
            let mem = parseBytePair(row.memory)
            let net = parseBytePair(row.network)
            let blk = parseBytePair(row.disk)
            let pids = Int(row.pids.trimmingCharacters(in: .whitespaces)) ?? 0
            return RuntimeDockerStats(
                id: row.id,
                cpuPercent: max(0, cpu),
                memoryUsageBytes: mem.0,
                memoryLimitBytes: mem.1,
                networkRxBytes: net.0,
                networkTxBytes: net.1,
                blockReadBytes: blk.0,
                blockWriteBytes: blk.1,
                pids: pids
            )
        }
        return RuntimeDockerReply(stats: parsed)
    }

    private static func logs(docker: URL, containerID: String, tail: Int) async throws -> RuntimeDockerReply {
        guard validContainerID(containerID) else {
            throw RuntimeFailure("Invalid Docker container identifier.")
        }
        let clamped = max(1, min(tail, 500))
        let out = await InfrastructureProcess.run(
            executable: docker,
            arguments: ["container", "logs", "--tail", String(clamped), containerID],
            timeout: 15,
            maxStdoutBytes: 262_144,
            combineStderr: true
        )
        guard out.exitCode == 0 else {
            throw RuntimeFailure("Could not load logs for this container.")
        }
        return RuntimeDockerReply(logs: out.stdout)
    }

    private static func perform(docker: URL, action: RuntimeDockerAction) async throws {
        let arguments: [String]
        let timeout: TimeInterval
        switch action {
        case .start(let id), .stop(let id), .restart(let id), .delete(let id):
            guard validContainerID(id) else {
                throw RuntimeFailure("Invalid Docker container identifier.")
            }
            let current = try await inventory(docker: docker).containers ?? []
            guard let item = current.first(where: { $0.id == id || $0.name == id }) else {
                throw RuntimeFailure("The selected container was not found. Refresh and try again.")
            }
            switch action {
            case .start:
                guard ["created", "exited", "stopped"].contains(item.state) else {
                    throw RuntimeFailure("This container is not stopped.")
                }
                arguments = ["container", "start", item.id]
            case .stop:
                guard item.state == "running" else {
                    throw RuntimeFailure("This container is not running.")
                }
                arguments = ["container", "stop", item.id]
            case .restart:
                guard item.state == "running" else {
                    throw RuntimeFailure("This container is not running.")
                }
                arguments = ["container", "restart", item.id]
            case .delete:
                guard ["created", "exited", "stopped"].contains(item.state) else {
                    throw RuntimeFailure("Stop this container before deleting it.")
                }
                arguments = ["container", "rm", item.id]
            default:
                return
            }
            timeout = 30
        case .pull(let image):
            let trimmed = image.trimmingCharacters(in: .whitespacesAndNewlines)
            guard RuntimeIsolation.isValid(image: trimmed) else {
                throw RuntimeFailure("Invalid Docker image reference.")
            }
            arguments = ["image", "pull", "--quiet", trimmed]
            timeout = 180
        case .removeImage(let id):
            guard validImageTarget(id) else {
                throw RuntimeFailure("Invalid Docker image identifier.")
            }
            arguments = ["image", "rm", id]
            timeout = 30
        case .createVolume(let name):
            guard validVolumeName(name) else {
                throw RuntimeFailure("Choose a valid volume name of 2–63 characters.")
            }
            arguments = ["volume", "create", name]
            timeout = 20
        case .deleteVolume(let name):
            guard validVolumeName(name) else {
                throw RuntimeFailure("Invalid Docker volume name.")
            }
            arguments = ["volume", "rm", name]
            timeout = 20
        }

        let out = await InfrastructureProcess.run(executable: docker, arguments: arguments, timeout: timeout)
        guard out.exitCode == 0 else {
            throw RuntimeFailure(dockerFailure(out))
        }
    }

    // MARK: - Validation & Parsing Helpers

    static func validContainerID(_ id: String) -> Bool {
        id.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,127}/) != nil
    }

    static func validVolumeName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{1,62}/) != nil
    }

    static func validImageTarget(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-") && value.utf8.count <= 255
            && value.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil
            && (value.wholeMatch(of: /sha256:[a-f0-9]{64}/) != nil || RuntimeIsolation.isValid(image: value))
    }

    static func parseBytePair(_ text: String) -> (Int64, Int64) {
        let parts = text.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return (0, 0) }
        return (parseBytes(parts[0]), parseBytes(parts[1]))
    }

    static func parseBytes(_ text: String) -> Int64 {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "--" else { return 0 }
        let numberPart = trimmed.prefix { $0.isNumber || $0 == "." }
        let unitPart = String(trimmed.dropFirst(numberPart.count)).trimmingCharacters(in: .whitespaces)
        guard let value = Double(numberPart) else { return 0 }
        let multiplier: Double
        switch unitPart {
        case "", "B": multiplier = 1
        case "kB", "KB": multiplier = 1_000
        case "MB": multiplier = 1_000_000
        case "GB": multiplier = 1_000_000_000
        case "TB": multiplier = 1_000_000_000_000
        case "KiB": multiplier = 1_024
        case "MiB": multiplier = 1_048_576
        case "GiB": multiplier = 1_073_741_824
        case "TiB": multiplier = 1_099_511_627_776
        default: multiplier = 1
        }
        return Int64(max(0, value * multiplier))
    }

    private static func decodeLines<Item: Decodable>(
        _ type: Item.Type, from output: String, decoder: JSONDecoder
    ) throws -> [Item] {
        try output.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return try decoder.decode(Item.self, from: Data(trimmed.utf8))
        }
    }

    private static func dockerFailure(_ output: InfrastructureProcess.Output) -> String {
        if output.timedOut {
            return "Docker timed out on the remote runtime. Check the daemon and try again."
        }
        let text = output.stderr.lowercased()
        if text.contains("permission denied") || text.contains("cannot connect to the docker daemon") || text.contains("is the docker daemon running") {
            return "Docker isn't running, or this Linux user cannot access the Docker daemon."
        }
        if text.contains("unauthorized") || text.contains("denied") || text.contains("authentication required") {
            return "Registry access denied on the remote runtime."
        }
        if text.contains("no such") || text.contains("not found") {
            return "Resource not found on the remote runtime. Refresh and try again."
        }
        if text.contains("in use") || text.contains("already in use") || text.contains("conflict") {
            return "This resource is currently in use on the remote runtime."
        }
        return "Docker operation failed (exit \(output.exitCode)). Check the remote runtime."
    }
}
