import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

private func waitForInstall(_ job: RuntimeInstallation, on fixture: Fixture, from key: RuntimeIdentity,
                            until condition: (RuntimeInstallation) -> Bool) async throws -> RuntimeInstallation {
    for _ in 0..<150 {
        let current = try #require(try await fixture.send(.status, from: key).status?.installation)
        #expect(current.id == job.id)
        if condition(current) { return current }
        if current.finished { throw RuntimeFailure(current.error ?? "Installation finished too early") }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw RuntimeFailure("Missing installation progress")
}

@Test func installProgressDuringRegistryDownload() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let key = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(key.id, setup: UUID())
    _ = try fixture.client("rxcode-service", #"""
        case "$2" in
            */registry.json)
                echo '{"agents":[{"id":"demo","name":"Demo","version":"1.2.3","distribution":{"binary":{"linux-aarch64":{"archive":"https://example.org/demo.zip","cmd":"./demo"},"linux-x86_64":{"archive":"https://example.org/demo.zip","cmd":"./demo"}}}}]}' > "$3" ;;
            */demo.zip)
                echo 'Content-Length: 10'
                printf 1234 > "$3"
                while [ -f "$3" ] && [ ! -f resume ]; do sleep 0.05; done
                printf 567890 >> "$3" ;;
            *) exit 1 ;;
        esac
        """#)
    _ = try fixture.client("unzip", """
        echo '#!/bin/sh' > demo
        while [ -f demo ] && [ ! -f finish ]; do sleep 0.05; done
        """)
    let command = RuntimeCommand.installRegistry(.acp("demo"), version: "1.2.3")
    let job = try #require(try await fixture.send(command, from: key).installation)
    #expect(job.progress?.phase == .resolving)
    let folder = fixture.root.appendingPathComponent("clients/" + job.id.uuidString)
    let download = try await waitForInstall(job, on: fixture, from: key) { $0.progress?.bytesPerSecond != nil }
    #expect(download.progress?.phase == .downloading)
    #expect(download.progress?.totalBytes == 10)
    #expect(download.progress?.downloadedBytes == 4)
    try Data().write(to: folder.appendingPathComponent("resume"))
    let extracting = try await waitForInstall(job, on: fixture, from: key) { $0.progress?.phase == .extracting }
    #expect(extracting.progress?.downloadedBytes == nil)
    try Data().write(to: folder.appendingPathComponent("finish"))
    let result = try await waitForInstall(job, on: fixture, from: key) { $0.finished }
    #expect(result.error == nil)
    #expect(result.progress == nil)
}

@Test func installProgressWhileNpmIsRunning() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let key = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(key.id, setup: UUID())
    _ = try fixture.client("npm", #"""
        case "$*" in *"--loglevel=info"*) ;; *) exit 1 ;; esac
        echo 'npm http fetch GET 200 https://example.org/demo.tgz 55ms' >&2
        while [ -f npm ] && [ ! -f resume ]; do sleep 0.05; done
        echo 'npm info run demo postinstall' >&2
        while [ -f npm ] && [ ! -f finish ]; do sleep 0.05; done
        exit 1
        """#)
    let job = try #require(try await fixture.send(.install(.codex), from: key).installation)
    let transfer = try await waitForInstall(job, on: fixture, from: key) { $0.progress?.phase == .downloading }
    #expect(transfer.progress?.packagesFetched == 1)
    try Data().write(to: fixture.root.appendingPathComponent("resume"))
    _ = try await waitForInstall(job, on: fixture, from: key) { $0.progress?.phase == .installing }
    try Data().write(to: fixture.root.appendingPathComponent("finish"))
    let result = try await waitForInstall(job, on: fixture, from: key) { $0.finished }
    #expect(result.error != nil)
    #expect(result.progress == nil)
}

@Test func installProgressForPackagesAndRedirects() throws {
    let npm = Process()
    let monitor = InstallMonitor(npm)
    let log = try #require(npm.standardError as? Pipe).fileHandleForWriting
    try log.write(contentsOf: Data("npm http fetch GET 200 https://example.org/demo 32ms\nnpm http fe".utf8))
    #expect(monitor.poll().phase == .downloading)
    #expect(monitor.progress.packagesFetched == nil)
    try log.write(contentsOf: Data("tch GET 200 https://example.org/demo.tgz 70ms\nnpm info run demo postinstall\n".utf8))
    #expect(monitor.poll().phase == .installing)
    #expect(monitor.progress.packagesFetched == 1)
    #expect(monitor.progress.totalBytes == nil)

    let uv = Process()
    let packages = InstallMonitor(uv)
    let output = try #require(uv.standardError as? Pipe).fileHandleForWriting
    try output.write(contentsOf: Data("Downloading demo (10MiB)\n Downloaded demo\nPrepared 1 package in 2s\n".utf8))
    #expect(packages.poll().phase == .installing)
    #expect(packages.progress.packagesFetched == 1)

    let curl = Process()
    let transfer = InstallMonitor(curl, download: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let headers = try #require(curl.standardOutput as? Pipe).fileHandleForWriting
    try headers.write(contentsOf: Data("HTTP/2 302\r\nContent-Length: 87\r\n\r\nHTTP/2 200\r\n".utf8))
    #expect(transfer.poll().totalBytes == nil)
    try headers.write(contentsOf: Data("content-length: 100\r\n\r\n".utf8))
    #expect(transfer.poll().totalBytes == 100)
}
