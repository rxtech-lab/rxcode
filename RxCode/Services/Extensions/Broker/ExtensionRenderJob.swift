import AVFoundation
import Foundation
import Observation
import RxCodeCore

/// The main actor serializes stop requests, removal and the one rename that publishes a movie.
@MainActor @Observable final class ExtensionRenderJob {
    let extensionID: String
    let session: String
    let composition: String
    private(set) var progress = 0
    private(set) var message: String?
    private(set) var result: URL?
    private(set) var running = true
    private var stopped = false
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var preparation: Task<Void, Error>?
    @ObservationIgnored private var pendingCleanup: ExtensionRenderOutput?

    init(extensionID: String, session: String, composition: String) {
        self.extensionID = extensionID
        self.session = session
        self.composition = composition
    }

    func cancel(_ reason: String = "Render cancelled.") {
        guard running, !stopped, result == nil else { return }
        stopped = true
        message = reason
        preparation?.cancel()
        guard let process, process.isRunning else { return }
        process.terminate()
        Task {
            try? await Task.sleep(for: .seconds(2))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    func drain() async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while running {
            guard .now < deadline else { throw IDEToolError.handlerFailed("Renderer is still stopping. Retry uninstall.") }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await cleanup()
    }

    private func cleanup() async throws {
        if let output = pendingCleanup {
            try await Task.detached { try output.clean() }.value
            pendingCleanup = nil
        }
    }

    private func check(_ current: () -> Bool) throws {
        guard !stopped, !Task.isCancelled, current() else {
            throw IDEToolError.handlerFailed(message ?? "The active checkout, turn or extension changed.")
        }
    }

    func run(root: URL, bin: URL, entry: String, output: String,
             current: @escaping () -> Bool, verify: @escaping () async throws -> Void) async throws -> URL {
        defer { running = false }
        do {
            let file = try await Task.detached { try ExtensionRenderOutput(root: root, output: output) }.value
            pendingCleanup = file
            try check(current)
            let task = Task.detached { try file.prepare(entry: entry) }
            preparation = task
            try await task.value
            try await verify()
            try check(current)
            // Foundation can shorten /private/var to /var. Seatbelt matches the kernel path.
            guard let resolved = realpath(bin.path, nil) else {
                throw IDEToolError.handlerFailed("The packaged renderer is missing. Reinstall the extension.")
            }
            defer { free(resolved) }
            let binaryRoot = String(cString: resolved)
            let renderer = Process()
            let pipe = Pipe()
            renderer.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
            renderer.currentDirectoryURL = file.directory
            renderer.environment = ["PATH": bin.path + ":/usr/bin:/bin", "RXCODE_PROGRESS": "1",
                                    "RXCODE_RENDER_DIRECTORY": file.directory.path, "TMPDIR": file.directory.path]
            renderer.arguments = ["-D", "BIN=" + binaryRoot, "-D", "JOB=" + file.directory.path, "-p", Self.profile,
                                  bin.appending(path: "motionswift").path, "render", "--compiler=portable",
                                  "--project", file.project.path, "--entry", entry, composition, file.video.path]
            renderer.standardInput = FileHandle.nullDevice
            renderer.standardOutput = FileHandle.nullDevice
            renderer.standardError = pipe
            try renderer.run()
            process = renderer
            let handle = pipe.fileHandleForReading
            let diagnostics = await Task.detached { [weak self] in
                var errors = ""
                do {
                    for try await line in handle.bytes.lines {
                        if line.hasPrefix("rxcode-progress "), let value = Int(line.dropFirst(16)) {
                            await self?.update(value)
                        } else { errors = String((errors + line + "\n").suffix(4096)) }
                    }
                } catch { errors = error.localizedDescription }
                renderer.waitUntilExit()
                return errors
            }.value
            process = nil
            try check(current)
            guard renderer.terminationStatus == 0 else {
                throw IDEToolError.handlerFailed(diagnostics.isEmpty ? "Render failed. Check the entry, assets and composition." : diagnostics)
            }
            let movie = AVURLAsset(url: file.video)
            guard try await movie.load(.isPlayable), try await movie.load(.duration).seconds > 0,
                  try await !movie.loadTracks(withMediaType: .video).isEmpty else {
                throw IDEToolError.handlerFailed("Renderer returned an unplayable movie.")
            }
            try await verify()
            try check(current)
            try file.commit()
            result = file.destination
            progress = 100
            try await cleanup()
            return file.destination
        } catch let failure as ExtensionFileAccess.Failure {
            message = failure == .tooLarge ? "A project file exceeds the 20 MiB access limit." :
                "Check the entry and output folder. Use paths inside the checkout, without links or sensitive files."
            try await cleanup()
            throw IDEToolError.handlerFailed(message ?? "Project access denied.")
        } catch {
            message = message ?? error.localizedDescription
            try await cleanup()
            throw IDEToolError.handlerFailed(message ?? error.localizedDescription)
        }
    }

    private func update(_ value: Int) { progress = min(99, max(0, value)) }

    private static let profile = """
    (version 1)
    (deny default)
    (import "system.sb")
    (allow file-read* (subpath (param "BIN")) (subpath (param "JOB")) (subpath "/System") (subpath "/usr") (subpath "/Library/Fonts") (literal "/dev/null") (literal "/dev/urandom"))
    (allow file-write* (subpath (param "JOB")) (literal "/dev/null"))
    (allow process-exec (subpath (param "BIN")) (literal "/usr/bin/env"))
    (allow process-fork sysctl-read mach-lookup)
    (allow signal (target self) (target children))
    (allow file-read-metadata)
    """
}
