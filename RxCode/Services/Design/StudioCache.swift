import AppKit
import Darwin
import Foundation
import RxCodeCore

/// The environment serializes requests. Startup runs separately so a download or
/// slow process never holds up the database, test accounts, or a second plan.
nonisolated final class StudioCache: @unchecked Sendable {
    typealias Installer = @Sendable (@escaping @Sendable (UUID) -> Void) async throws -> URL
    private let installer: Installer
    private let directory: URL
    private let scope: StudioServiceScope?
    private var data: URL { directory.appending(path: "Cache", directoryHint: .isDirectory) }
    private var selection: URL { directory.appending(path: "cache-executable.txt") }

    private let lock = NSLock()
    private var generation = UUID()
    private var startup: Task<Void, Never>?
    private var process: StudioCacheProcess?
    private var executable: URL?
    private var phase = "stopped"
    private var logs = ""
    private var downloadID: UUID?
    private var error = ""
    private var damaged = false

    init(
        directory: URL,
        scope: StudioServiceScope? = nil,
        installer: @escaping Installer = { try await StudioCacheInstaller.install(tracking: $0) }
    ) {
        self.directory = directory
        self.scope = scope
        self.installer = installer
    }

    func seedVerification(in directory: URL) throws {
        if FileManager.default.fileExists(atPath: selection.path) {
            try FileManager.default.copyItem(at: selection, to: directory.appending(path: selection.lastPathComponent))
        }
    }

    func waitForStartup() async throws {
        // A slow download must not hold up verification of unrelated services.
        for _ in 0..<40 {
            guard lock.withLock({ ["starting", "installing"].contains(phase) }) else { return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @discardableResult
    func perform(_ op: String, _ args: [String: Any]) throws -> Any {
        switch op {
        case "cache.start":
            start(automatic: args["automatic"] as? Bool == true)
        case "cache.choose":
            guard let path = args["path"] as? String, path.hasPrefix("/"),
                  FileManager.default.isExecutableFile(atPath: path) else {
                throw DesignFormatError("Select a local executable.")
            }
            try Data(path.utf8).write(to: selection, options: .atomic)
            stop()
            start()
        case "cache.cancel": stop(cancelled: true)
        case "cache.stop": stop()
        case "cache.status": return status()
        case "cache.reset":
            try resetDamagedFiles()
        default:
            guard let server = lock.withLock({ phase == "ready" ? process : nil }),
                  server.running else {
                throw StudioServiceError("Cache unavailable. Check Test Services.", code: "unavailable")
            }
            return try server.connect().perform(op, args)
        }
        return true
    }

    private func status() -> [String: Any] {
        lock.withLock {
            if let server = process, phase == "ready", !server.running {
                phase = "startFailed"
                error = "The cache server stopped unexpectedly."
                logs = server.logs
                process = nil
            }
            return [
                "phase": phase, "error": error, "logs": logs, "damaged": damaged,
                "downloadID": downloadID?.uuidString ?? ""
            ]
        }
    }

    private func stop(cancelled: Bool = false) {
        lock.withLock {
            generation = UUID()
            startup?.cancel()
            startup = nil
            process?.stop()
            process = nil
            executable = nil
            phase = cancelled ? "downloadFailed" : "stopped"
            error = cancelled ? "Download cancelled." : ""
            downloadID = nil
            logs = ""
            damaged = false
        }
    }

    private func start(automatic: Bool = false) {
        lock.withLock {
            // Opening another preview must not silently retry a failed or cancelled install.
            guard !automatic || phase == "stopped" else { return }
            guard phase != "starting", phase != "installing", phase != "ready" || process?.running != true else { return }
            generation = UUID()
            let token = generation
            let local = FileManager.default.fileExists(atPath: selection.path)
            phase = local ? "starting" : "installing"
            error = ""
            logs = ""
            damaged = false
            downloadID = nil
            startup = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.launch(token: token, local: local)
            }
        }
    }

    private func launch(token: UUID, local: Bool) async {
        do {
            let binary: URL
            if local {
                binary = URL(fileURLWithPath: try String(contentsOf: selection, encoding: .utf8))
            } else {
                binary = try await installer { [weak self] id in
                    guard let self else { return }
                    self.lock.withLock { if self.generation == token { self.downloadID = id } }
                }
            }
            try Task.checkCancellation()
            lock.withLock { if generation == token { phase = "starting" } }
            let output = try await WebDesignProcess.run(
                executable: binary.path, arguments: ["--version"], cwd: directory, environment: [:], timeout: .seconds(5)
            )
            guard output.exitCode == 0,
                  output.stdout.firstMatch(of: /^(Valkey|Redis) server v=([0-9]+)\./).flatMap({ Int($0.2) }).map({ $0 >= 7 }) == true else {
                throw DesignFormatError("Select valkey-server or redis-server version 7 or newer.")
            }
            let server = try lock.withLock {
                guard generation == token else { throw CancellationError() }
                let server = try StudioCacheProcess(binary: binary, data: data)
                process = server
                executable = binary
                return server
            }
            for _ in 0..<150 {
                try Task.checkCancellation()
                guard server.running else { break }
                if server.ready {
                    lock.withLock {
                        guard generation == token else { return }
                        phase = "ready"
                        startup = nil
                        if let scope {
                            DispatchQueue.main.async {
                                NotificationCenter.default.post(name: .studioEditorChanged, object: scope)
                            }
                        }
                    }
                    return
                }
                try await Task.sleep(for: .milliseconds(60))
            }
            throw DesignFormatError("Cache startup failed. Check the server log and retry.")
        } catch {
            lock.withLock {
                guard generation == token else { return }
                process?.stop()
                logs = process?.logs ?? ""
                process = nil
                startup = nil
                phase = phase == "installing" ? "downloadFailed" : "startFailed"
                self.error = error is CancellationError ? "Download cancelled." : error.localizedDescription
                let lower = logs.lowercased()
                damaged = phase == "startFailed" && ["append only file", "append-only file", "aof", "rdb", "database file"].contains {
                    lower.contains($0)
                } && (try? FileManager.default.contentsOfDirectory(atPath: data.path).isEmpty) == false
            }
        }
    }

    /// Keep the old files until the replacement answers an authenticated ping.
    /// This runs under the environment's write gate, including any rollback.
    private func resetDamagedFiles() throws {
        guard let binary = lock.withLock({ phase == "startFailed" && damaged && process == nil ? executable : nil }) else {
            throw DesignFormatError("Only damaged cache files can be reset.")
        }
        let staged = directory.appending(path: "Cache-staged-\(UUID())")
        let files = FileManager.default
        try files.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard renamex_np(data.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? files.removeItem(at: staged)
            throw failure
        }
        do {
            let replacement = try StudioCacheProcess(binary: binary, data: data)
            for _ in 0..<40 where replacement.running {
                if replacement.ready {
                    lock.withLock {
                        process = replacement
                        phase = "ready"
                        logs = ""
                        error = ""
                        damaged = false
                    }
                    try? files.removeItem(at: staged)
                    return
                }
                usleep(50_000)
            }
            replacement.stop()
            throw DesignFormatError("Cache recovery failed. The previous files were retained.")
        } catch {
            guard renamex_np(data.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
                throw DesignFormatError("Could not restore the cache. Its original files are saved at \(staged.path).")
            }
            try? files.removeItem(at: staged)
            throw error
        }
    }
}

nonisolated private final class StudioCacheProcess: @unchecked Sendable {
    private let process = Process()
    private let port: UInt16
    private let password = UUID().uuidString + UUID().uuidString
    private let output = Pipe()
    private let reader = DispatchQueue(label: "app.rxlab.studio.cache.logs")
    private var source: DispatchSourceRead?
    private var recent = Data()
    private var termination: NSObjectProtocol?

    var running: Bool { process.isRunning }
    var ready: Bool { (try? connect().command(["PING"]) as? String) == "PONG" }
    var logs: String {
        reader.sync {
            // A fast crash can precede dispatch of the final pipe read.
            drain()
            let text = String(decoding: recent, as: UTF8.self)
            return Self.redacted(text, password: password)
        }
    }

    private func drain() {
        guard source?.isCancelled == false else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno == EAGAIN { return }
            guard count > 0 else { source?.cancel(); return }
            recent.append(contentsOf: buffer.prefix(count))
            if recent.count > 16_384 {
                recent = Data(recent.suffix(16_384).drop(while: { $0 != 10 }))
            }
        }
    }

    static func redacted(_ text: String, password: String) -> String {
        text.replacingOccurrences(of: password, with: "[redacted]")
            .split(separator: "\n")
            .filter { line in
                !["requirepass", "password", "auth ", "://", "token", "secret", "aof-load-truncated no"].contains {
                    line.localizedCaseInsensitiveContains($0)
                }
            }
            .suffix(10).joined(separator: "\n")
    }

    init(binary: URL, data: URL) throws {
        port = try WebDesignPreviewServer.allocateLoopbackPort()
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Supply the configuration over stdin so the password cannot appear in
        // the process list, service directory, launch environment or arguments.
        let input = Pipe()
        let config = """
        bind 127.0.0.1
        port \(port)
        protected-mode yes
        daemonize no
        requirepass \(password)
        save ""
        appendonly yes
        appendfsync always
        aof-load-truncated no
        """
        try input.fileHandleForWriting.write(contentsOf: Data(config.utf8))
        try input.fileHandleForWriting.close()
        process.executableURL = binary
        process.arguments = ["-"]
        process.currentDirectoryURL = data
        process.environment = [:]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        let handle = output.fileHandleForReading
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) >= 0 else { throw POSIXError(.EIO) }
        let stream = DispatchSource.makeReadSource(fileDescriptor: fd, queue: reader)
        stream.setEventHandler { [weak self] in self?.drain() }
        stream.setCancelHandler { try? handle.close() }
        source = stream
        stream.resume()
        try process.run()
        termination = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak process] _ in
            if process?.isRunning == true { process?.terminate() }
        }
    }

    func connect() throws -> StudioCacheClient { try StudioCacheClient(port: port, password: password) }

    func stop() {
        if process.isRunning {
            process.terminate()
            let until = Date().addingTimeInterval(1.5)
            while process.isRunning && Date() < until { usleep(20_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
    }

    deinit {
        if let termination { NotificationCenter.default.removeObserver(termination) }
        source?.cancel()
        stop()
    }
}
