import Foundation
import Testing
@testable import RxCodeCore

@Suite("Run profile service routing")
struct RunLaunchPlanTests {
    private func profile(_ command: String, routing: RunRoutingConfiguration = .init()) -> RunProfile {
        RunProfile(projectId: UUID(), name: "Web", bash: .init(command: command), routing: routing)
    }

    @Test("Saved profiles default to Automatic and preserve advanced routing options")
    func compatibility() throws {
        let value = profile("vite", routing: .init(
            mode: .environment, variable: "APP_PORT", preferredPort: 9876,
            rewriteHost: true, useHTTPS: true, serviceIDs: [8000: "API"]
        ))
        let data = try JSONEncoder().encode(value)
        let restored = try JSONDecoder().decode(RunProfile.self, from: data)
        #expect(restored.routing == value.routing)
        #expect(restored.routing.useHTTPS)
        var legacyRouting = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if var routingDict = legacyRouting["routing"] as? [String: Any] {
            routingDict.removeValue(forKey: "useHTTPS")
            legacyRouting["routing"] = routingDict
        }
        let withoutHTTPS = try JSONDecoder().decode(
            RunProfile.self,
            from: JSONSerialization.data(withJSONObject: legacyRouting)
        )
        #expect(!withoutHTTPS.routing.useHTTPS)
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "routing")
        let legacy = try JSONDecoder().decode(RunProfile.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.routing == .init())
    }

    @Test("Direct server commands receive the expected argument or environment variable")
    func frameworkCommands() {
        let commands = [
            ("vite", 5173, "vite --port 41001"),
            ("next dev", 3000, "next dev --port 41001"),
            ("npx nuxt dev", 3000, "npx nuxt dev --port 41001"),
            ("astro dev", 4321, "astro dev --port 41001"),
            ("node --inspect server.js", 3000, "export PORT=41001"),
            ("python3 -m http.server --bind 127.0.0.1", 8000, "--bind 127.0.0.1 41001"),
        ]
        for (command, port, expected) in commands {
            let plan = RunLaunchPlan(profile: profile(command), projectPath: "/")
            #expect(plan.preferredPort == port)
            #expect(plan.recognized && plan.injectsPort)
            #expect(plan.applying(port: 41001, to: [command]).joined(separator: "\n").contains(expected))
        }
    }

    @Test("Explicit arguments stay intact, including Python positional ports")
    func fixedPorts() {
        for command in [
            "vite --port=3000", "next dev -p 3000", "nuxt dev --port '3000'", "PORT=3000 node server.js",
            "python3 -m http.server -d 'site root' 3000", "python3 -m http.server 3000 --bind 127.0.0.1"
        ] {
            let plan = RunLaunchPlan(profile: profile(command), projectPath: "/")
            #expect(plan.fixedPort == 3000)
            #expect(!plan.injectsPort)
            #expect(plan.applying(port: 41001, to: [command]) == ["export RXCODE_PORT=41001", command])
        }
    }

    @Test("Wrappers, compound commands and ordinary builds get no appended flags")
    func unrecognizedCommands() {
        for command in ["concurrently vite next", "turbo dev", "nx serve", "vite && next dev",
                        "vite | tee log", "vite\nnext dev", "next build", "vite build", "make"] {
            let plan = RunLaunchPlan(profile: profile(command), projectPath: "/")
            #expect(!plan.recognized && !plan.injectsPort)
            #expect(plan.applying(port: 41001, to: [command]) == ["export RXCODE_PORT=41001", command])
        }
    }

    @Test("Custom, environment and disabled modes never append flags")
    func advancedModes() {
        let python = #"python3 -m http.server "$RXCODE_PORT""#
        let custom = RunLaunchPlan(profile: profile(python, routing: .init(mode: .custom)), projectPath: "/")
        #expect(custom.injectsPort)
        #expect(custom.applying(port: 41001, to: [python]) == ["export RXCODE_PORT=41001", python])
        let env = RunLaunchPlan(profile: profile("vite", routing: .init(mode: .environment, variable: "API_PORT", preferredPort: 8888)), projectPath: "/")
        #expect(env.preferredPort == 8888)
        #expect(env.applying(port: 41001, to: ["vite"]) == ["export RXCODE_PORT=41001", "export API_PORT=41001", "vite"])
        let disabled = RunLaunchPlan(profile: profile("vite", routing: .init(mode: .disabled)), projectPath: "/")
        #expect(!disabled.recognized && !disabled.injectsPort)
        #expect(disabled.applying(port: 41001, to: ["vite"]) == ["vite"])
        for name in ["PORT; echo bad", "RXCODE_EXECUTION_ID", "3PORT", "A[2]"] {
            let invalid = RunLaunchPlan(profile: profile("vite", routing: .init(mode: .environment, variable: name)), projectPath: "/")
            #expect(invalid.applying(port: 41001, to: ["vite"]).last == "exit 64")
        }
    }

    @Test("Read scripts in the selected working directory and use each manager's separator")
    func packageScripts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let web = root.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = #"{"scripts":{"dev":"vite","both":"concurrently vite next","api":"node --inspect=9088 server.js","fixed":"next dev --port 3000"}}"#
        let file = web.appendingPathComponent("package.json")
        try manifest.write(to: file, atomically: true, encoding: .utf8)
        for manager in PackageManager.allCases {
            let value = RunProfile(
                projectId: UUID(), name: "Dev", type: .packageScript, bash: .init(workingDirectory: "./web"),
                package: .init(packageManager: manager, script: "dev")
            )
            let plan = RunLaunchPlan(profile: value, projectPath: root.path)
            let script = RunTaskExecutor.buildWrapperScript(profile: value, projectPath: root.path, launchPlan: plan, port: 41001)
            let suffix = manager == .npm ? "-- --port 41001" : "--port 41001"
            #expect(script.contains("\(manager.runPrefix) 'dev' \(suffix)"))
        }
        func inspect(_ command: String) -> RunLaunchPlan {
            RunLaunchPlan(profile: profile(command), projectPath: web.path)
        }
        let command = "npm run dev -- --host 127.0.0.1"
        #expect(inspect(command).applying(port: 41001, to: [command]).last == command + " --port 41001")
        #expect(inspect("npm run dev -- --port 4567").fixedPort == 4567)
        #expect(!inspect("npm run both").injectsPort)
        #expect(inspect("pnpm run fixed").fixedPort == 3000)
        #expect(inspect("yarn api").command.contains("--inspect=9088"))
        #expect(try String(contentsOf: file, encoding: .utf8) == manifest)
    }

    #if os(macOS)
    @Test("Only the main process inherits routing variables and the marker identifies its PID")
    func subshellEnvironment() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("it's the main PID")
        let log = root.appendingPathComponent("command output.log")
        let id = UUID()
        var value = profile(
            #"/bin/zsh -fc 'echo "main $$ $PORT $RXCODE_PORT $RXCODE_EXECUTION_ID"; exit 17'"#,
            routing: .init(mode: .environment)
        )
        value.beforeSteps = [.init(command: #"echo "before $PORT $RXCODE_PORT $RXCODE_EXECUTION_ID""#)]
        value.afterSteps = [.init(command: #"echo "after $PORT $RXCODE_PORT $RXCODE_EXECUTION_ID""#)]
        let plan = RunLaunchPlan(profile: value, projectPath: root.path)
        let script = RunTaskExecutor.buildWrapperScript(
            profile: value, projectPath: root.path, outputLogPath: log.path, launchPlan: plan,
            port: 41001, executionID: id, markerURL: marker
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", script]
        process.environment = [
            "PORT": "3000", "RXCODE_PORT": "prior", "RXCODE_EXECUTION_ID": "old", "ZDOTDIR": root.path
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 17)
        // The service reads the log as soon as the wrapper exits.
        let finalLog = try String(contentsOf: log, encoding: .utf8)
        #expect(finalLog.hasSuffix("[rxcode] exited with code 17\n"))
        let pid = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(pid != String(process.processIdentifier))
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(finalLog == output)
        #expect(output.contains("before 3000 prior old"))
        #expect(output.contains("main \(pid) 41001 41001 \(id.uuidString)"))
        #expect(output.contains("after 3000 prior old"))
    }
    #endif
}
