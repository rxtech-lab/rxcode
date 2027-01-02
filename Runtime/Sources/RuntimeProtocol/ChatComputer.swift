import Foundation

/// What the owner lets a WhatsApp turn do on this computer. Both are off until the owner turns them on,
/// and turning one on is the approval: nobody is asked again for each command.
public struct ComputerAccess: Codable, Sendable, Equatable {
    public let commands: Bool
    public let files: Bool
    public static let none = ComputerAccess(commands: false, files: false)

    public init(commands: Bool, files: Bool) {
        self.commands = commands
        self.files = files
    }

    /// In a group others ask too, so files are never offered there, whatever the server says.
    public func tools(group: Bool) -> [ComputerTool] {
        (commands ? [.run] : []) + (files && !group ? [.read, .write, .list] : [])
    }
}

/// The bridge tools behind `ComputerAccess`. The client's own shell and file tools stay off,
/// so this is the only way a turn reaches a computer.
public enum ComputerTool: String, CaseIterable, Sendable {
    case run = "computer_run"
    case read = "computer_read_file"
    case write = "computer_write_file"
    case list = "computer_list_files"

    public static let names = Set(allCases.map(\.rawValue))
    public static let commandLimit: TimeInterval = 120

    public func description(group: Bool) -> String {
        switch self {
        case .run where group:
            "Run a shell command in an empty Linux container without network. It is thrown away after this answer."
        case .run: "Run a shell command for your owner. It stops after \(Int(Self.commandLimit)) seconds."
        case .read: "Read a text file."
        case .write: "Create a text file or replace its whole content."
        case .list: "List a folder."
        }
    }

    private var fields: [String] {
        switch self {
        case .run: ["command"]
        case .read, .list: ["path"]
        case .write: ["path", "content"]
        }
    }

    /// JSON Schema of the input. Every field is required text.
    public var schema: Data {
        let fields = fields
        let properties = fields.map { "\"\($0)\":{\"type\":\"string\"}" }.joined(separator: ",")
        let required = fields.map { "\"\($0)\"" }.joined(separator: ",")
        return Data("{\"type\":\"object\",\"properties\":{\(properties)},\"required\":[\(required)],\"additionalProperties\":false}".utf8)
    }
}

#if os(macOS) || os(Linux)
import Synchronization
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Runs the computer tools of one turn, and stops everything when the turn ends.
public actor ChatComputer {
    public struct Failure: LocalizedError, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// Where commands run.
    public struct Place: Sendable {
        let prefix: [String]
        let directory: URL?
        let remove: [String]

        /// This computer, as the user who runs the app.
        public static func computer(in directory: URL) -> Place { .init(prefix: [], directory: directory, remove: []) }

        /// A running container of the agent, which isn't ours to remove.
        public static func container(_ name: String, docker: URL) -> Place {
            .init(prefix: [docker.path, "exec", "--interactive", name], directory: nil, remove: [])
        }
    }

    /// A new container for one group turn. Nothing of this computer is mounted into it and it has no network,
    /// so neither files nor devices at home can be reached. It ends by itself if this app can't remove it.
    public struct Box: Sendable {
        let tool: String
        let name: String
        let start: [String]
        let remove: [String]
        static let lifetime = "900"

        public static func apple(_ tool: String, image: String, name: String) -> Box {
            .init(tool: tool, name: name, start: [
                "run", "--detach", "--rm", "--init", "--name", name, "--network", "none", "--no-dns", "--cap-drop", "ALL",
                "--cpus", "2", "--memory", "1G", "--workdir", "/tmp", "--progress", "none", image, "sleep", lifetime,
            ], remove: ["delete", "--force", name])
        }

        public static func docker(_ tool: URL, image: String, user: String, name: String, label: String) -> Box {
            .init(tool: tool.path, name: name, start: [
                "run", "--detach", "--rm", "--init", "--pull=never", "--name", name, "--label", label, "--network=none",
                "--user", user, "--cap-drop=ALL", "--security-opt=no-new-privileges", "--pids-limit=256",
                "--cpus=2", "--memory=1g", "--workdir", "/tmp", image, "sleep", lifetime,
            ], remove: ["rm", "--force", name])
        }

        public func open() async throws -> Place {
            let result = await ChatComputer.execute([tool] + start, limit: 60)
            guard result.code == 0 else {
                _ = await ChatComputer.execute([tool] + remove, limit: 30)
                throw Failure(ChatComputer.noContainer)
            }
            return .init(prefix: [tool, "exec", "--interactive", name], directory: nil, remove: [tool] + remove)
        }
    }

    public static let noContainer = "Commands can't run in groups right now, because the container isn't available on this computer."
    public static let preparing = "The container is still getting ready. Try again in a few minutes."

    private let tools: Set<ComputerTool>
    private let patience: Duration
    private let place: Task<Place, Error>
    private let stopped = Stop()

    /// - Parameter open: Starts at once, so that the first command doesn't have to wait for it.
    public init(tools: [ComputerTool], patience: Duration = .seconds(90), open: @escaping @Sendable () async throws -> Place) {
        self.tools = Set(tools)
        self.patience = patience
        place = Task { try await open() }
    }

    public func call(_ name: String, _ arguments: [String: String]) async throws -> String {
        guard let tool = ComputerTool(rawValue: name), tools.contains(tool) else {
            throw Failure("This tool isn't available in this chat.")
        }
        guard !stopped.isSet else { throw Failure("This turn ended.") }
        let place = try await ready()
        let inContainer = !place.prefix.isEmpty
        let limit = ComputerTool.commandLimit
        let result: Output
        if tool == .run {
            guard let command = arguments["command"], !command.isEmpty, command.utf8.count <= 20_000 else { throw Failure("Enter a command.") }
            // Ending `exec` doesn't end the command inside the container.
            let shell = inContainer ? ["timeout", "-k", "5", String(Int(limit)), "sh", "-c", command] : Self.shell + [command]
            result = await Self.execute(place.prefix + shell, directory: place.directory, limit: limit + (inContainer ? 10 : 0), stop: stopped)
        } else {
            guard let path = arguments["path"], !path.isEmpty, path.utf8.count <= 4096, !path.contains("\0") else { throw Failure("Enter a path.") }
            let content = tool == .write ? Data((arguments["content"] ?? "").utf8) : nil
            guard (content?.count ?? 0) <= 1_000_000 else { throw Failure("This file is too large.") }
            // The path is an argument, never part of the script.
            result = await Self.execute(place.prefix + ["/bin/sh", "-c", Self.script(tool), "sh", path],
                                        input: content, directory: place.directory, limit: 30, stop: stopped)
        }
        guard !stopped.isSet else { throw Failure("This turn ended.") }
        var text = result.text
        if result.truncated { text += "\n[The rest is left out.]" }
        if result.timedOut { text += "\n[Stopped, because it took too long.]" }
        else if result.code != 0 { text += "\n[Exit code \(result.code.map(String.init) ?? "unknown")]" }
        return text.isEmpty ? (tool == .write ? "Saved." : "[No output]") : text
    }

    /// Stops what still runs and removes the container.
    public nonisolated func close() {
        stopped.set()
        place.cancel()
        Task.detached { [place] in
            guard let remove = try? await place.value.remove, !remove.isEmpty else { return }
            _ = await Self.execute(remove, limit: 30)
        }
    }

    /// Opening goes on after the wait, so the next question can find a downloaded image.
    private func ready() async throws -> Place {
        let place = place, patience = patience
        return try await withThrowingTaskGroup(of: Place?.self) { group in
            let (wake, signal) = AsyncStream<Void>.makeStream()
            let watcher = Task { _ = await place.result; signal.finish() }
            defer { watcher.cancel(); group.cancelAll() }
            group.addTask {
                for await _ in wake {}
                return Task.isCancelled ? nil : try await place.value
            }
            group.addTask {
                try await Task.sleep(for: patience)
                return nil
            }
            guard let found = try await group.next() ?? nil else { throw Failure(Self.preparing) }
            return found
        }
    }

    // MARK: Processes

    private static let shell: [String] = {
        #if os(macOS)
        ["/bin/zsh", "-lc"]
        #else
        [FileManager.default.isExecutableFile(atPath: "/bin/bash") ? "/bin/bash" : "/bin/sh", "-lc"]
        #endif
    }()

    private static func script(_ tool: ComputerTool) -> String {
        // "~" is the home folder, and a leading dash never becomes an option.
        let path = #"case "$1" in "~") p=$HOME;; "~/"*) p=$HOME/${1#??};; /*) p=$1;; *) p=./$1;; esac; "#
        switch tool {
        case .read: return path + #"head -c 60000 "$p""#
        case .write: return path + #"mkdir -p "$(dirname "$p")" && cat > "$p""#
        default: return path + #"ls -la "$p" | head -n 400"#
        }
    }

    final class Stop: Sendable {
        private let flag = Atomic<Bool>(false)
        var isSet: Bool { flag.load(ordering: .acquiring) }
        func set() { flag.store(true, ordering: .releasing) }
    }

    struct Output: Sendable {
        var text = ""
        var truncated = false
        var timedOut = false
        /// Missing if it never started or was stopped.
        var code: Int32?
    }

    /// Only these variables describe the user. The others belong to this app.
    private static let shared: Set<String> = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "TMPDIR", "DOCKER_HOST", "XDG_RUNTIME_DIR"]
    private static let keep = 40_000

    static func execute(_ command: [String], input: Data? = nil, directory: URL? = nil, limit: TimeInterval,
                        stop: Stop = Stop()) async -> Output {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: run(command, input: input, directory: directory, limit: limit, stop: stop))
            }
        }
    }

    /// Blocks. Output and errors arrive together, in order.
    private static func run(_ command: [String], input: Data?, directory: URL?, limit: TimeInterval, stop: Stop) -> Output {
        let process = Process(), output = Pipe(), stdin = input.map { _ in Pipe() }
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.environment = ProcessInfo.processInfo.environment.filter { shared.contains($0.key) }
        if let directory { process.currentDirectoryURL = directory }
        if let stdin { process.standardInput = stdin } else { process.standardInput = FileHandle.nullDevice }
        process.standardOutput = output
        process.standardError = output
        guard (try? process.run()) != nil else { return Output(text: "Could not start.") }
        try? output.fileHandleForWriting.close()
        if let stdin, let input {
            DispatchQueue.global(qos: .userInitiated).async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        defer { try? output.fileHandleForReading.close() }

        let fd = output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(limit)
        var result = Output(), data = Data(), open = true
        var buffer = [UInt8](repeating: 0, count: 16384)
        func take() -> Int {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                if data.count < keep { data.append(contentsOf: buffer.prefix(count)) } else { result.truncated = true }
            }
            return count
        }
        while true {
            if stop.isSet || Date() > deadline {
                result.timedOut = !stop.isSet
                end(process)
                break
            }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if open, poll(&poller, 1, 100) > 0 {
                if take() > 0 { continue }
                open = false
            }
            // A program left running in the background can keep the output open.
            if let code = exitCode(process) {
                result.code = code
                // It may have written since the last look. A full pipe is the most that can be waiting,
                // and a program in the background may go on writing.
                var left = 65536
                while open, left > 0, poll(&poller, 1, 0) > 0 {
                    let count = take()
                    if count <= 0 { break }
                    left -= count
                }
                break
            }
            if !open { Thread.sleep(forTimeInterval: 0.02) }
        }
        for _ in 0..<50 where process.isRunning { Thread.sleep(forTimeInterval: 0.01) }
        if !process.isRunning { process.waitUntilExit() }
        result.truncated = result.truncated || data.count > keep
        result.text = String(decoding: data.prefix(keep), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    /// Nil while the process runs. Foundation on Linux notices an exit only after its children ended too.
    private static func exitCode(_ process: Process) -> Int32? {
        var info = siginfo_t()
        if waitid(P_PID, id_t(process.processIdentifier), &info, WEXITED | WNOHANG | WNOWAIT) == 0 {
            #if canImport(Glibc)
            let (pid, status) = (info._sifields._sigchld.si_pid, info._sifields._sigchld.si_status)
            #else
            let (pid, status) = (info.si_pid, info.si_status)
            #endif
            return pid == 0 ? nil : info.si_code == CLD_EXITED ? status : 128 + status
        }
        return process.isRunning ? nil : process.terminationStatus
    }

    private static func end(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 1 else { return }
        kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
    }
}
#endif
