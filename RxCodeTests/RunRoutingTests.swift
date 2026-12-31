import AppKit
import RxCodeCore
import Testing
@testable import RxCode

@MainActor
@Suite(.serialized)
struct RunRoutingTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    // Keep interactive shell startup files out of port allocation and retry timing.
    private var shellPreset: EnvironmentPreset {
        EnvironmentPreset(name: "Local", manualVars: [.init(key: "ZDOTDIR", value: root.path)])
    }

    private func withService(_ body: (RunService, RunRouteRegistry, RunRouteTLSAuthority, Project) async throws -> Void) async throws {
        _ = NSApplication.shared
        let path = root.appendingPathComponent("shop")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let authority = RunRouteTLSAuthority(directory: root.appendingPathComponent("ca", isDirectory: true))
        let routes = RunRouteRegistry(file: root.appendingPathComponent("routes.json"), tlsAuthority: authority)
        let service = RunService(routes: routes)
        do {
            try await body(service, routes, authority, Project(name: "Shop", path: path.path))
        } catch {
            await service.shutdown()
            await routes.shutdown()
            throw error
        }
        await service.shutdown()
        await routes.shutdown()
    }

    private func wait(for task: RunTask, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !ready() {
            guard .now < deadline, !task.status.isTerminal else {
                Issue.record("Run \(task.status.label): \(task.problem ?? task.terminalOutputTail)")
                throw CocoaError(.executableRuntimeMismatch)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func endpoint(_ task: RunTask) async throws -> RunEndpoint {
        try await wait(for: task) { !task.endpoints.isEmpty }
        let value = try #require(task.endpoints.first)
        try #require(value.url != nil, "\(value.issue ?? "Missing bookmark")")
        return value
    }

    /// Connect directly to the router, independent of the system's .localhost resolver.
    private func request(_ bookmark: URL) async throws -> String {
        let host = try #require(bookmark.host)
        let port = try #require(bookmark.port)
        return try await Task.detached {
            let curl = Process(), output = Pipe()
            curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curl.arguments = ["-sS", "--max-time", "5", "--noproxy", "*", "-i",
                              "-H", "Host: \(host):\(port)", "http://127.0.0.1:\(port)/"]
            curl.standardOutput = output
            try curl.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            curl.waitUntilExit()
            try #require(curl.terminationStatus == 0)
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    @Test func simultaneousWorktreesRerunAndMissingCheckout() async throws {
        try await withService { service, routes, _, project in
            let cart = root.appendingPathComponent("cart")
            for args in [["init", "-q"], ["-c", "user.name=Test", "-c", "user.email=test@example.org",
                                         "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "Initial"],
                         ["worktree", "add", "-q", "--detach", cart.path]] {
                _ = try await GitHelper.readOutput(args, at: project.path)
            }
            for (dir, label) in [(URL(fileURLWithPath: project.path), "main"), (cart, "cart")] {
                try "CHECKOUT=\(label)".write(to: dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
                try FileManager.default.createDirectory(at: dir.appendingPathComponent("web"), withIntermediateDirectories: true)
            }
            var preset = shellPreset
            preset.loadFromFile = true
            preset.envFilePath = ".env"
            var profile = RunProfile(projectId: project.id, name: "Web",
                bash: .init(command: "/usr/bin/python3 -m http.server --bind 127.0.0.1",
                            workingDirectory: "web", environments: [preset]),
                routing: .init(preferredPort: 3000),
                beforeSteps: [.init(command: #"echo "$CHECKOUT" > index.html"#)])
            let main = service.start(profile: profile, project: project)
            let linked = service.start(profile: profile, project: project, checkout: cart.path)
            #expect(main.status == .starting && linked.status == .starting)
            let first = try await endpoint(main)
            let second = try await endpoint(linked)
            let home = try #require(first.url)
            let bookmark = try #require(second.url)
            #expect(first.listener.port != second.listener.port)
            #expect(home != bookmark)
            #expect(try await request(home).hasSuffix("main\n"))
            #expect(try await request(bookmark).hasSuffix("cart\n"))
            #expect(service.displayName(for: linked).contains("cart"))
            service.stop(taskId: linked.id)
            #expect(linked.endpoints.first?.url == bookmark)
            let inactive = try await request(bookmark).lowercased()
            #expect(inactive.contains("503 service unavailable") && inactive.contains("cache-control: no-store"))
            #expect(try await request(home).hasSuffix("main\n"))

            profile.name = "Renamed"
            profile.routing.preferredPort = second.listener.port == 31001 ? 31002 : 31001
            let next = try #require(service.rerun(taskID: linked.id, updatedProfile: profile))
            let replacement = try await endpoint(next)
            #expect(next.context.executionID != linked.context.executionID)
            #expect(next.endpoints.map(\.id) == ["primary"])
            #expect(replacement.url == bookmark)
            #expect(replacement.listener.port != second.listener.port)
            #expect(!second.listener.stillListening)
            #expect(try await request(bookmark).hasSuffix("cart\n"))
            await service.shutdown()
            #expect(!first.listener.stillListening && !replacement.listener.stillListening)
            try FileManager.default.removeItem(at: cart)
            let missing = try #require(service.rerun(taskID: next.id))
            try await wait(for: missing) { missing.status.isTerminal }
            #expect(missing.problem?.contains("missing") == true)
            #expect(missing.endpoints.isEmpty)
            service.clearFinished()

            await routes.shutdown()
            let restored = RunRouteRegistry(
                file: root.appendingPathComponent("routes.json"),
                tlsAuthority: RunRouteTLSAuthority(directory: root.appendingPathComponent("ca", isDirectory: true))
            )
            await restored.restore()
            let saved = try await restored.hostname(instance: linked.context.key, service: "primary", project: "New", profile: "New")
            #expect(saved == bookmark.host)
            #expect(await restored.routerPort == bookmark.port)
            try await restored.retire(.checkout(linked.context.checkoutRoot))
            let recreated = try await restored.hostname(instance: linked.context.key, service: "primary", project: "Shop", profile: "Web")
            #expect(recreated != saved)
            await restored.shutdown()
        }
    }

    @Test func wrapperFailureRecoversMissingWaitStatus() {
        let output = "EADDRINUSE 41000\n\n[rxcode] exited with code 1\n"
        #expect(WaitStatus(rawStatus: 0, output: output) == .exited(1))
        #expect(WaitStatus(rawStatus: 17 << 8, output: output) == .exited(17))
        #expect(WaitStatus(rawStatus: SIGTERM, output: output) == .signaled(SIGTERM))
        #expect(WaitStatus(rawStatus: 0, output: output + "more output\n") == .exited(0))
        #expect(WaitStatus(rawStatus: 0, output: output + "\n[rxcode] exited with code 0\n") == .exited(0))
        #expect(WaitStatus(rawStatus: 0, output: "\n[rxcode] exited with code 256\n") == .exited(0))
    }

    @Test func boundedRetriesSkipSetupAndCleanup() async throws {
        try await withService { service, _, _, project in
            var profile = RunProfile(projectId: project.id, name: "Conflict",
                bash: .init(command: #"echo "EADDRINUSE $RXCODE_PORT"; exit 1"#, environments: [shellPreset]),
                routing: .init(mode: .custom))
            let task = service.start(profile: profile, project: project)
            try await wait(for: task) { task.status.isTerminal }
            #expect(task.attemptedPorts.count == 3)
            #expect(task.problem?.contains("in use") == true)
            #expect(task.status == .failed(1))
            #expect(task.exitCode == 1)
            profile.beforeSteps = [.init(command: "echo setup >> steps")]
            profile.afterSteps = [.init(command: "echo cleanup >> steps")]
            let guarded = service.start(profile: profile, project: project)
            try await wait(for: guarded) { guarded.status.isTerminal }
            #expect(guarded.attemptedPorts.count == 1)
            let steps = try String(contentsOfFile: project.path + "/steps", encoding: .utf8)
            #expect(steps == "setup\ncleanup\n")
        }
    }

    @Test func ignoredPortRapidRerunsAndOrdinaryCommands() async throws {
        try await withService { service, _, _, project in
            var profile = RunProfile(projectId: project.id, name: "API",
                bash: .init(command: "/usr/bin/python3 -m http.server 0 --bind 127.0.0.1", environments: [shellPreset]),
                routing: .init(mode: .environment, preferredPort: 3000))
            var task = service.start(profile: profile, project: project)
            let old = try await endpoint(task)
            #expect(old.listener.port != task.assignedPort)
            for _ in 0..<4 { task = try #require(service.rerun(taskID: task.id)) }
            let current = try await endpoint(task)
            #expect(!old.listener.stillListening)
            #expect(current.url == old.url)
            #expect(service.activeTasks.count == 1)
            profile.routing = .init()
            profile.bash.command = "echo done"
            let ordinary = service.start(profile: profile, project: project)
            try await wait(for: ordinary) { ordinary.status.isTerminal }
            #expect(ordinary.status == .succeeded)
            #expect(!ordinary.detecting && ordinary.endpoints.isEmpty)
            #expect(!current.listener.stillListening)
        }
    }

    @Test func httpsRoutingPublishesAndServesHTTPS() async throws {
        try await withService { service, _, authority, project in
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: project.path).appendingPathComponent("web"),
                withIntermediateDirectories: true
            )
            try "secure-ok\n".write(
                to: URL(fileURLWithPath: project.path).appendingPathComponent("web/index.html"),
                atomically: true,
                encoding: .utf8
            )
            let caPath = try await authority.ensureCACertificateFile().path
            let profile = RunProfile(
                projectId: project.id,
                name: "Secure",
                bash: .init(
                    command: "/usr/bin/python3 -m http.server --bind 127.0.0.1",
                    workingDirectory: "web",
                    environments: [shellPreset]
                ),
                routing: .init(preferredPort: 3000, useHTTPS: true)
            )
            let task = service.start(profile: profile, project: project)
            let published = try await endpoint(task)
            let url = try #require(published.url)
            #expect(url.scheme == "https")
            let host = try #require(url.host)
            let port = try #require(url.port)
            let body = try await Task.detached {
                let curl = Process(), output = Pipe(), errors = Pipe()
                curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
                curl.arguments = [
                    "-sS", "--max-time", "5", "--noproxy", "*",
                    "--cacert", caPath,
                    "--resolve", "\(host):\(port):127.0.0.1",
                    "https://\(host):\(port)/",
                ]
                curl.standardOutput = output
                curl.standardError = errors
                try curl.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                let err = errors.fileHandleForReading.readDataToEndOfFile()
                curl.waitUntilExit()
                try #require(curl.terminationStatus == 0, "\(String(decoding: err, as: UTF8.self))")
                return String(decoding: data, as: UTF8.self)
            }.value
            #expect(body == "secure-ok\n")
        }
    }
}
