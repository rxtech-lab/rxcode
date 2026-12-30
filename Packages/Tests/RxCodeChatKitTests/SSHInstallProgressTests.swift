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
            #expect(update.stage == .manifest && !update.operation.canCancel)
            #expect(deploy.stage == .verifying && !deploy.operation.canCancel)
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
    }
#endif
