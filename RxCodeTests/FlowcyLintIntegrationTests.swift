import CryptoKit
import Foundation
import RxCodeCore
import XCTest
@testable import RxCode

@MainActor
final class FlowcyLintIntegrationTests: XCTestCase {
    private func state() -> AppState {
        let workspace = AppWorkspace(id: UUID().uuidString, name: "Lint", createdAt: .now, updatedAt: .now)
        return AppState(core: AppCore(), workspace: workspace, startBackgroundServices: false)
    }

    func testSuccessfulTurnUsesOriginalWorktreeOnceAfterRepairs() async throws {
        let app = state()
        let window = WindowState()
        let project = Project(name: "Demo", path: "/project")
        app.projects = [project]
        let id = UUID()
        let thread = ChatSession(id: "thread-A", projectId: project.id)
        app.threadStore.upsert(thread.summary)
        app.updateState(thread.id) {
            $0.lastTurnID = id
            $0.todoContinuationSource = id
            $0.worktreePath = "/worktree-A"
        }
        window.currentSessionId = "thread-B"
        let (calls, signal) = AsyncStream<String>.makeStream()
        func schedule(_ queued: Bool, _ repairing: Bool) -> Task<Void, Never>? {
            app.scheduleTurnLint(sessionKey: thread.id, streamID: id, root: "/worktree-A",
                                 hasQueue: queued, repairing: repairing, enabled: { _ in true }, scan: { path in
                signal.yield(path)
                return try JSONDecoder().decode(LintReport.self, from: Data(#"{"scanId":"scan","exitCode":0}"#.utf8))
            })
        }
        XCTAssertNil(schedule(true, false))
        XCTAssertNil(schedule(false, true))
        app.updateState(thread.id) { $0.liveBackgroundTaskIds = ["busy"] }
        XCTAssertNil(schedule(false, false))
        app.updateState(thread.id) { $0.liveBackgroundTaskIds = [] }
        let task = try XCTUnwrap(schedule(false, false))
        XCTAssertNil(schedule(false, false))
        await task.value
        signal.finish()
        var roots = [String]()
        for await root in calls { roots.append(root) }
        XCTAssertEqual(roots, ["/worktree-A"])
        let reports = app.stateForSession(thread.id).messages.flatMap(\.toolCalls)
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.first?.result?.contains("Lint passed") == true)
        XCTAssertTrue(app.stateForSession("thread-B").messages.isEmpty)
    }

    func testOlderLintCannotPostAfterNewTurn() async throws {
        let app = state()
        let id = UUID()
        let (started, start) = AsyncStream<Void>.makeStream()
        let (resume, finish) = AsyncStream<Void>.makeStream()
        app.updateState("A") { $0.lastTurnID = id; $0.todoContinuationSource = id }
        let task = try XCTUnwrap(app.scheduleTurnLint(
            sessionKey: "A", streamID: id, root: "/A", hasQueue: false, repairing: false,
            enabled: { _ in true }, scan: { _ in
                start.finish()
                for await _ in resume {}
                return LintReport(interrupted: "older", findings: [], failure: "Stale")
            }
        ))
        for await _ in started {}
        app.updateState("A") { $0.lastTurnID = UUID() }
        finish.finish()
        await task.value
        XCTAssertTrue(app.stateForSession("A").messages.isEmpty)
    }

    func testDeferredAndInterruptedTurnsLeaveTheRepairEligible() async throws {
        let app = state()
        let failed = UUID()
        let repaired = UUID()
        let key = "deferred"
        app.updateState(key) {
            $0.lastTurnID = failed
            $0.todoContinuationSource = failed
        }
        func schedule(_ id: UUID, repairing: Bool = false) -> Task<Void, Never>? {
            app.scheduleTurnLint(sessionKey: key, streamID: id, root: "/A", hasQueue: false,
                                 repairing: repairing, enabled: { _ in true }, scan: { _ in
                try JSONDecoder().decode(LintReport.self, from: Data(#"{"scanId":"repair","exitCode":0}"#.utf8))
            })
        }
        XCTAssertNil(schedule(failed, repairing: true))
        app.updateState(key) { $0.todoContinuationSource = nil }
        XCTAssertNil(schedule(failed))
        app.updateState(key) {
            $0.lastTurnID = repaired
            $0.todoContinuationSource = repaired
            $0.queueDispatchInProgress = true
        }
        XCTAssertNil(schedule(failed))
        XCTAssertNil(schedule(repaired))
        app.updateState(key) { $0.queueDispatchInProgress = false; $0.planMode = true }
        XCTAssertNil(schedule(repaired))
        app.updateState(key) { $0.planMode = false }
        let task = try XCTUnwrap(schedule(repaired))
        await task.value
        XCTAssertNil(schedule(repaired))
        XCTAssertEqual(app.stateForSession(key).messages.flatMap(\.toolCalls).count, 1)
    }

    func testNewestStableCompatibleReleaseUsesNumericOrdering() throws {
        let data = Data("""
        [
            {"tag_name":"v2.0.0","draft":false,"prerelease":false},
            {"tag_name":"v1.11.0","draft":true,"prerelease":false},
            {"tag_name":"v1.12.0","draft":false,"prerelease":true},
            {"tag_name":"v1.10.1-beta","draft":false,"prerelease":false},
            {"tag_name":"v1.10.0","draft":false,"prerelease":false},
            {"tag_name":"v1.9.0","draft":false,"prerelease":false}
        ]
        """.utf8)
        XCTAssertEqual(try FlowcyLintInstallation.latestCompatibleVersion(from: data), LintVersion("1.10.0"))
        XCTAssertThrowsError(try FlowcyLintInstallation.latestCompatibleVersion(from: Data("[]".utf8)))
    }

    func testLocalBuildDoesNotReplaceGitHubDownload() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let local = dir.appending(path: "local-test")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["flowcylint", "flowcylint-swift"] {
            try FileManager.default.createSymbolicLink(at: local.appending(path: name), withDestinationURL: URL(filePath: "/usr/bin/true"))
        }
        try Data("local-test".utf8).write(to: dir.appending(path: "active"))
        do {
            _ = try await FlowcyLintInstallation(directory: dir).executable()
            XCTFail("Expected a GitHub download")
        } catch let error as LintRunnerError {
            XCTAssertTrue(error.localizedDescription.contains("GitHub"))
        }
    }

    func testInvalidReleaseKeyFailsBeforeNetworking() async throws {
        let installation = FlowcyLintInstallation(publicKey: Data())
        do {
            _ = try await installation.install { _ in XCTFail("Expected an immediate key configuration error") }
            XCTFail("An empty release key was accepted")
        } catch let error as LintRunnerError {
            XCTAssertTrue(error.localizedDescription.contains("release key"))
        }
    }

    func testSignedReleaseRequiresOneCorrectArchiveForThisMac() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let key = Curve25519.Signing.PrivateKey()
        let install = FlowcyLintInstallation(directory: dir, publicKey: key.publicKey.rawRepresentation)
        let version = try XCTUnwrap(LintVersion("1.5.0"))
        let target = FlowcyLintInstallation.target
        let entry = ["target": target, "archive": "flowcylint-\(target).zip", "sha256": String(repeating: "0", count: 64)]
        var wrongArchive = entry
        wrongArchive["archive"] = "flowcylint-linux-arm64.zip"
        var otherPlatform = wrongArchive
        otherPlatform["target"] = "linux-arm64"
        for entries in [[otherPlatform], [entry, entry], [wrongArchive]] {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": version.description, "catalog": "abc", "commit": "def", "targets": entries
            ])
            let signature = try key.signature(for: data)
            do {
                _ = try await install.activate(file: dir.appending(path: "unused.zip"), manifest: data,
                                               signature: signature, version: version, progress: { _ in })
                XCTFail("Accepted invalid release targets")
            } catch let error as LintRunnerError {
                XCTAssertTrue(error.localizedDescription.contains("does not match"))
            }
        }
    }

    func testSignedUpgradeKeepsPreviousPairAndRejectsTampering() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let pair = dir.appending(path: "pair")
        try FileManager.default.createDirectory(at: pair, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = Curve25519.Signing.PrivateKey()
        let install = FlowcyLintInstallation(directory: dir, publicKey: key.publicKey.rawRepresentation)
        let target = FlowcyLintInstallation.target
        let old = try XCTUnwrap(LintVersion("1.9.0"))
        let new = try XCTUnwrap(LintVersion("1.10.0"))
        XCTAssertLessThan(old, new)
        let runner = FlowcyLintRunner(installation: install)
        var inFlight: Task<LintReport, Error>?
        defer { inFlight?.cancel() }
        var previous: URL?
        for version in [old, new] {
            let zip = dir.appending(path: "\(version).zip")
            let reply = #"{"version":"\#(version)","target":"\#(target)","catalog":"abc","commit":"def","protocol":1,"factVersion":1}"#
            let server = #"""
            #!/bin/zsh
            set -eu
            if [[ "$1" == version ]]; then echo '\#(reply)'; exit 0; fi
            read -r request
            id=$(echo "$request" | /usr/bin/plutil -extract id raw -o - -)
            scan=$(echo "$request" | /usr/bin/plutil -extract params.scanId raw -o - -)
            if [[ "\#(version)" == "1.9.0" ]]; then
                printf '{"method":"finding","params":{"scanId":"%s","finding":{"rule":"test","path":"a","severity":"warning","message":"started","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}}}}}\n' "$scan"
                for attempt in {1..500}; do
                    [[ -f "$0:h/resume" ]] && break
                    sleep 0.05
                done
                [[ -f "$0:h/resume" ]] || exit 1
            fi
            [[ "$("$0:h/flowcylint-swift" --pair)" == "\#(version)" ]] || exit 2
            printf '{"id":%s,"result":{"scanId":"%s","exitCode":0}}\n' "$id" "$scan"
            """#
            let helper = "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 1; else echo \(version); fi\n"
            for (name, body) in [("flowcylint", server), ("flowcylint-swift", helper)] {
                let path = pair.appending(path: name)
                try body.write(to: path, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
            }
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", pair.path, zip.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            let digest = try SHA256.hash(data: Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
            // Upgrade from a six-target release to one shipping only the current Mac architecture.
            var targets = ["linux", "windows"].flatMap { ["\($0)-arm64", "\($0)-amd64"] }
            targets += version == old ? ["darwin-arm64", "darwin-amd64"] : [target]
            let entries = targets.map { ["target": $0, "archive": "flowcylint-\($0).zip", "sha256": digest] }
            let data = try JSONSerialization.data(withJSONObject: [
                "version": version.description, "catalog": "abc", "commit": "def", "targets": entries
            ])
            let signature = try key.signature(for: data)
            do {
                _ = try await install.activate(file: zip, manifest: data + Data([0x20]), signature: signature,
                                               version: version, progress: { _ in })
                XCTFail("Installed an archive from a modified manifest")
            } catch let error as LintRunnerError {
                XCTAssertTrue(error.localizedDescription.contains("signature"))
            }
            if let previous {
                let cancelled = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await install.activate(file: zip, manifest: data, signature: signature,
                                                      version: version, progress: { _ in })
                }
                do {
                    _ = try await cancelled.value
                    XCTFail("Activated a cancelled update")
                } catch is CancellationError { }
                let active = try await install.executable()
                XCTAssertEqual(active, previous)
            }
            let installed = try await install.activate(file: zip, manifest: data, signature: signature,
                                                       version: version, progress: { _ in })
            let active = try await install.executable()
            XCTAssertEqual(installed, active)
            let activeVersion = await install.installedVersion
            XCTAssertEqual(activeVersion, version)
            if let previous {
                XCTAssertNotEqual(previous, active)
                let next = try await runner.scan(root: dir.path)
                XCTAssertEqual(next.exitCode, 0)
                try Data().write(to: previous.deletingLastPathComponent().appending(path: "resume"))
                let oldReport = try await inFlight?.value
                XCTAssertEqual(oldReport?.exitCode, 0)
            } else {
                let (started, signal) = AsyncStream<Void>.makeStream()
                inFlight = Task {
                    defer { signal.finish() }
                    return try await runner.scan(root: dir.path) { _ in signal.yield(()) }
                }
                for await _ in started { break }
                do {
                    try await runner.removeInstallation()
                    XCTFail("Removed the helper while a scan still needed it")
                } catch let error as LintRunnerError {
                    XCTAssertTrue(error.localizedDescription.contains("in use"))
                }
            }
            previous = active
            try Data("changed".utf8).write(to: zip)
            do {
                _ = try await install.activate(file: zip, manifest: data, signature: signature,
                                               version: version, progress: { _ in })
                XCTFail("Installed a modified archive")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("checksum"))
            }
            let stillActive = try await install.executable()
            XCTAssertEqual(stillActive, installed)
        }

        let policy = dir.appending(path: "lint.yaml")
        try Data("schemaVersion: 1".utf8).write(to: policy)
        let local = dir.appending(path: "local-test")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try await runner.removeInstallation()
        let version = await install.installedVersion
        XCTAssertNil(version)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(remaining.contains("active"))
        XCTAssertFalse(remaining.contains { $0.hasPrefix("1.9.0-") || $0.hasPrefix("1.10.0-") })
        XCTAssertTrue(remaining.contains("local-test"))
        XCTAssertEqual(try String(contentsOf: policy, encoding: .utf8), "schemaVersion: 1")
    }
}
