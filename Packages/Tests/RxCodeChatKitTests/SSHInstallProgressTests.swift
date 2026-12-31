#if os(macOS)
    import Foundation
    import Testing
    @testable import RxCodeChatKit

    struct SSHInstallProgressTests {
        @MainActor @Test func cancellationFreezesTheMeterWhileSSHFinishes() {
            let progress = SSHSetupProgress(.setup)
            progress.report(.uploading, bytes: 30, total: 100)
            let before = progress.fraction
            progress.cancelling = true
            progress.report(.uploading, bytes: 100, total: 100)
            progress.advance(to: .installing)
            #expect(progress.fraction == before)
            #expect(progress.message == "Cancelling…")
        }

        @MainActor @Test func transfersAdvanceWithinTheirStageAndIgnoreLateReports() {
            let progress = SSHSetupProgress(.setup, checkTools: true)
            #expect(progress.fraction == 0)
            progress.report(.downloading, bytes: 0, total: 100)
            let start = progress.fraction
            progress.report(.downloading, bytes: 50, total: 100)
            let half = progress.fraction
            progress.report(.downloading, bytes: 100, total: 100)
            #expect(start < half && half < progress.fraction)
            #expect(abs((start + progress.fraction) / 2 - half) < 0.0001)
            progress.report(.uploading, bytes: 60, total: 100)
            let sent = progress.fraction
            progress.report(.uploading, bytes: 5, total: 100)
            #expect(progress.fraction == sent)
            progress.advance(to: .starting)
            progress.report(.uploading, bytes: 100, total: 100)
            #expect(progress.transfer == nil)
            #expect(progress.stage == .starting)
            #expect(progress.fraction > sent && progress.fraction < 1)
            progress.advance(to: .tools)
            #expect(progress.fraction < 1)
        }

        @MainActor @Test func existingServerAndRepairPathsSkipUnusedSteps() {
            let existing = SSHSetupProgress(.setup)
            existing.advance(to: .checking)
            let checked = existing.fraction
            existing.advance(to: .lingering)
            #expect(existing.fraction > checked)
            existing.advance(to: .testing)
            existing.advance(to: .tools)
            #expect(existing.stage == .testing)
            let inspection = SSHSetupProgress(.inspect, checkTools: true)
            inspection.advance(to: .checking)
            inspection.advance(to: .tools)
            #expect(inspection.stage == .tools)
            #expect(inspection.operation.canCancel)
            let update = SSHSetupProgress(.update)
            let deploy = SSHSetupProgress(.deploy)
            #expect(update.stage == .manifest && update.operation.canCancel)
            #expect(deploy.stage == .verifying && deploy.operation.canCancel)
            deploy.report(.uploading, bytes: 100, total: 100)
            #expect(deploy.message == "Finishing upload…")
            let startup = SSHSetupProgress(.keepRunning)
            startup.advance(to: .starting)
            #expect(startup.fraction == 0.5)
        }

        @Test func reportsBytesWrittenIncludingPartialLastChunk() throws {
            let chunk = 512 * 1024
            let data = Data(repeating: 7, count: chunk + 10).dropFirst(3)
            let archive = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try Data().write(to: archive, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: archive) }
            let output = try FileHandle(forWritingTo: archive)
            var events: [SSHInstallProgress] = []
            try SSHConnection.writeArchive(data, to: output) { events.append($0) }
            try output.close()
            #expect(try Data(contentsOf: archive) == data)
            #expect(events == [
                .uploading(sent: 0, total: data.count),
                .uploading(sent: chunk, total: data.count),
                .uploading(sent: data.count, total: data.count),
            ])
        }

        @Test func reportsOnlyCompleteOrderedInstallerMarkers() {
            var reader = SSHInstallProgressReader()
            var events: [SSHInstallProgress] = []
            var output = Data("banner\nrxcode:starting\nrxcode:unpack".utf8)
            reader.read(output) { events.append($0) }
            #expect(events.isEmpty)

            output.append(contentsOf: "ing\nrxcode:unpacking\nrxcode:installing\nrxcode:starting extra\n".utf8)
            reader.read(output) { events.append($0) }
            #expect(events == [.unpacking, .installing])

            output.append(contentsOf: "rxcode:starting\nrxcode:starting\n".utf8)
            reader.read(output) { events.append($0) }
            #expect(events == [.unpacking, .installing, .starting])
        }

        @Test func streamsInstallMarkersBeforeProcessExits() async throws {
            final class Recorder: @unchecked Sendable {
                private let lock = NSLock()
                private var timestamps: [SSHInstallProgress: TimeInterval] = [:]
                func record(_ event: SSHInstallProgress, at elapsed: TimeInterval) {
                    lock.withLock { timestamps[event] = elapsed }
                }
                func snapshot() -> [SSHInstallProgress: TimeInterval] {
                    lock.withLock { timestamps }
                }
            }
            let recorder = Recorder()
            let started = ProcessInfo.processInfo.systemUptime
            let script = """
                cat >/dev/null
                echo rxcode:unpacking
                sleep 0.25
                echo rxcode:installing
                sleep 0.25
                echo rxcode:starting
                sleep 0.25
                """
            _ = try await SSHConnection.runProcess(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", script],
                input: Data("payload".utf8),
                idleTimeout: 5
            ) { event in
                if case .uploading = event { return }
                recorder.record(event, at: ProcessInfo.processInfo.systemUptime - started)
            }
            let total = ProcessInfo.processInfo.systemUptime - started
            let recorded = recorder.snapshot()
            let unpacking = try #require(recorded[.unpacking])
            let installing = try #require(recorded[.installing])
            let starting = try #require(recorded[.starting])
            #expect(unpacking < total - 0.35)
            #expect(installing > unpacking + 0.1)
            #expect(starting > installing + 0.1)
        }

        @Test func cancellingRunningSSHProcessTerminatesPromptly() async throws {
            let started = ProcessInfo.processInfo.systemUptime
            let task = Task {
                try await SSHConnection.runProcess(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "cat >/dev/null; sleep 30"],
                    input: Data("payload".utf8),
                    idleTimeout: 30
                )
            }
            try await Task.sleep(for: .milliseconds(150))
            task.cancel()
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
            #expect(ProcessInfo.processInfo.systemUptime - started < 3.0)
        }

        @Test func stalledInstallTimesOutWithStageSpecificError() async throws {
            let started = ProcessInfo.processInfo.systemUptime
            do {
                _ = try await SSHConnection.runProcess(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "cat >/dev/null; echo rxcode:unpacking; echo rxcode:installing; sleep 30"],
                    input: Data("payload".utf8),
                    idleTimeout: 0.45
                )
                Issue.record("Expected stalled process to time out")
            } catch {
                #expect(error.localizedDescription.contains("installing"))
                #expect(ProcessInfo.processInfo.systemUptime - started < 3.0)
            }

            do {
                _ = try await SSHConnection.runProcess(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "cat >/dev/null; sleep 30"],
                    input: Data("payload".utf8),
                    idleTimeout: 0.35
                )
                Issue.record("Expected stalled upload completion to time out")
            } catch {
                #expect(error.localizedDescription.contains("finishing the upload"))
            }
        }

        @Test func classifiesSSHStderrDiagnosticsWithoutLeakingRawText() async throws {
            do {
                _ = try await SSHConnection.runProcess(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "echo 'cat: write error: No space left on device' >&2; exit 1"],
                    idleTimeout: 5
                )
                Issue.record("Expected non-zero exit to throw")
            } catch let error as SSHCommandFailure {
                #expect(error.status == 1)
                #expect(error.localizedDescription.contains("disk space"))
            }

            let muxFailure = SSHCommandFailure(
                status: 255,
                stderr: "Control socket connect(/Users/test/.ssh/rxcode-1): No such file or directory"
            )
            #expect(muxFailure.localizedDescription.contains("SSH session closed"))

            let generic = SSHCommandFailure(status: 42, stderr: "untrusted remote banner text")
            #expect(generic.localizedDescription.contains("exit 42"))
            #expect(!generic.localizedDescription.contains("untrusted remote banner text"))
        }
    }
#endif
