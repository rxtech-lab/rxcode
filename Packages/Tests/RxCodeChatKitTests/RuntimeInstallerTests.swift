import Foundation
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeInstallerTests {
    /// Replays scripted replies and advances a fake clock by a minute per poll.
    @MainActor final class Script {
        var replies: [Result<RuntimeReply, Error>]
        var installs = 0
        var polls = 0
        var time = Date(timeIntervalSince1970: 0)
        init(_ replies: [Result<RuntimeReply, Error>]) { self.replies = replies }

        func installer(installed: Bool = false) -> RuntimeInstaller {
            RuntimeInstaller(
                machine: "server", installed: installed,
                request: { command in
                    if case .install = command { self.installs += 1 } else { self.polls += 1 }
                    let next = self.replies.count > 1 ? self.replies.removeFirst() : self.replies[0]
                    return try next.get()
                },
                pause: { _ in self.time += 60 }, now: { self.time })
        }
    }

    private func status(
        _ installed: [RuntimeProvider] = [], _ installation: RuntimeInstallation? = nil
    ) -> Result<RuntimeReply, Error> {
        var reply = RuntimeReply()
        reply.status = .init(
            name: "server", system: "Linux", architecture: "x86_64", version: "0.1.0", cores: 1, memory: 1,
            uptime: 1, availableDisk: nil, active: 0, pending: 0, installed: installed, permissions: [],
            lingers: nil, installation: installation)
        return .success(reply)
    }

    private func started(_ item: RuntimeInstallation) -> Result<RuntimeReply, Error> {
        var reply = RuntimeReply()
        reply.installation = item
        return .success(reply)
    }

    private let timeout = Result<RuntimeReply, Error>.failure(URLError(.timedOut))

    @Test func openCodeUsesTheSelectedRegistryRelease() async throws {
        let installer = RuntimeInstaller(machine: "server", installed: false, request: { command in
            guard case .installRegistry(.acp("opencode"), version: "2.7.0") = command else {
                throw RuntimeFailure("Expected the OpenCode registry release")
            }
            return RuntimeReply()
        })
        try await installer.install(.acp("opencode"), version: "2.7.0")
    }

    @Test func waitsForTheReportedResult() async throws {
        var item = RuntimeInstallation(provider: .codex)
        let running = item
        item.finished = true
        let script = Script([started(running), status([], running), timeout, status([.codex], item)])
        try await script.installer().install(.codex)
        #expect(script.installs == 1)
        #expect(script.polls == 3)
    }

    @Test func followsProgressAcrossALostStatusReply() async throws {
        var job = RuntimeInstallation(provider: .acp("antigravity-acp"))
        job.progress = .init(.resolving)
        let initial = started(job)
        job.progress = .init(.downloading)
        job.progress?.downloadedBytes = 42
        job.progress?.totalBytes = 100
        let transfer = status([], job)
        job.progress = .init(.extracting)
        let extraction = status([], job)
        job.finished = true
        let script = Script([initial, transfer, timeout, extraction, status([job.provider], job)])
        var updates = [RuntimeInstallation.Progress]()
        try await script.installer().install(job.provider, version: "1.6.2") { updates.append($0) }
        #expect(updates.map(\.phase) == [.resolving, .downloading, .extracting])
        #expect(updates.compactMap(\.downloadedBytes) == [42])
    }

    @Test func onlyUsesPercentagesForKnownDownloadSizes() {
        var activity = RuntimeInstallActivity(progress: .init(.downloading))
        activity.progress?.downloadedBytes = 40
        #expect(activity.fraction == nil)
        activity.progress?.totalBytes = 0
        #expect(activity.fraction == nil)
        activity.progress?.totalBytes = 100
        #expect(activity.fraction == 0.4)
        activity.progress?.phase = .installing
        #expect(activity.fraction == nil)
    }

    @Test func uninstallFollowsOnlyRemovalJobs() async throws {
        var removal = RuntimeInstallation(provider: .codex)
        removal.uninstalling = true
        var completed = removal
        completed.finished = true
        let script = Script([timeout, status([.codex], removal), status([], completed)])
        try await script.installer(installed: true).uninstall(.codex)
        #expect(script.replies.count == 1)

        let previous = RuntimeInstallation(provider: .codex, finished: true)
        let stale = Script([timeout, status([.codex], previous)])
        await #expect(throws: RuntimeFailure.self) { try await stale.installer(installed: true).uninstall(.codex) }
    }

    @Test func reportsAFailedInstallation() async {
        var item = RuntimeInstallation(provider: .codex)
        let running = item
        item.finished = true
        item.error = "npm failed"
        let script = Script([started(running), status([], item)])
        await #expect { try await script.installer().install(.codex) } throws: {
            $0.localizedDescription == "npm failed"
        }
    }

    @Test func reportsARestartedRuntime() async {
        let script = Script([started(.init(provider: .codex)), status()])
        await #expect(throws: RuntimeFailure.self) { try await script.installer().install(.codex) }
    }

    /// The original failure: 0.1.0 holds the reply until npm exits, so the request times out.
    @Test func olderRuntimeSucceedsAfterATimeout() async throws {
        let script = Script([timeout, timeout, status(), status([.codex])])
        try await script.installer().install(.codex)
        #expect(script.installs == 1)
    }

    @Test func olderRuntimeEventuallyGivesUp() async {
        let script = Script([timeout, status()])
        await #expect(throws: RuntimeFailure.self) { try await script.installer().install(.codex) }
        #expect(script.polls == 5)
    }

    @Test func olderRuntimeCannotConfirmAnUpdate() async {
        let script = Script([timeout, status([.codex])])
        await #expect(throws: RuntimeFailure.self) {
            try await script.installer(installed: true).install(.codex)
        }
    }

    @Test func rejectedInstallationIsNotPolled() async {
        let script = Script([.failure(RuntimeFailure("Install Node.js with npm on the runtime first"))])
        await #expect(throws: RuntimeFailure.self) { try await script.installer().install(.codex) }
        #expect(script.polls == 0)
    }
}
