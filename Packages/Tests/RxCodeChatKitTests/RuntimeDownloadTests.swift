import Foundation
import RuntimeProtocol
import enum RxCodeSync.AgentAttachmentTransfer
import Testing
@testable import RxCodeChatKit

struct RuntimeDownloadTests {
    private let advertised = "http://1.1.1.1:38151/runtime"
    private let relay = URL(string: "wss://relay.example.com/ws")
    private let project = UUID()
    private let limit = Int64(AgentAttachmentTransfer.maximumSize)

    private func range(_ token: String, offset: Int64 = 0) -> RuntimeCommand {
        .readRange(project, path: "archive", revision: token, offset: offset, count: 12)
    }

    private func metadata(_ token: String, size: Int64) -> RuntimeFileMetadata {
        var info = RuntimeFileMetadata(size: size, revision: token, sha256: Data().runtimeDigest)
        info.downloadURL = advertised
        return info
    }

    @Test func onlyOversizedRangesUseTheAdvertisedAddress() throws {
        #expect(RuntimeFileMetadata.attachmentLimit == AgentAttachmentTransfer.maximumSize)
        let machine = ExecutionMachine(id: "host", direct: nil, relay: relay, name: "Linux")
        var routes = RuntimeDownloadRoutes()
        let url = try #require(URL(string: advertised))
        routes.received(metadata("exact", size: limit), on: machine)
        #expect(routes.endpoint(for: range("exact"), default: nil) == nil)
        let info = metadata("large", size: limit + 1)
        routes.received(info, on: machine)
        #expect(routes.endpoint(for: range("large"), default: nil) == url)
        #expect(routes.endpoint(for: .status, default: nil) == nil)
        #expect(routes.endpoint(for: .fileMetadata(project, path: "archive"), default: nil) == nil)
        #expect(routes.endpoint(for: range("different"), default: nil) == nil)
        routes.failed(range("large"), at: url)
        #expect(routes.endpoint(for: range("large", offset: 12), default: nil) == nil)
        routes.received(info, on: machine)
        #expect(routes.endpoint(for: range("large"), default: nil) == url)
        var legacy = info
        legacy.downloadURL = nil
        routes.received(legacy, on: machine)
        #expect(routes.endpoint(for: range("large"), default: nil) == nil)
    }

    @Test func explicitPairingsTakePriorityAndFailuresStayScopedToTheRevision() throws {
        let direct = try #require(URL(string: "http://192.168.1.2:38151/runtime"))
        let machine = ExecutionMachine(id: "host", direct: direct, relay: relay, name: "Linux")
        var routes = RuntimeDownloadRoutes()
        for token in ["first", "second"] {
            routes.received(metadata(token, size: limit + 1), on: machine)
        }
        #expect(routes.endpoint(for: range("first"), default: direct) == direct)
        routes.failed(range("first"), at: direct)
        #expect(routes.endpoint(for: range("first", offset: 12), default: direct) == nil)
        #expect(routes.endpoint(for: range("second"), default: direct) == direct)
        #expect(routes.endpoint(for: .workspaces, default: direct) == direct)
        let directOnly = ExecutionMachine(id: "host", direct: direct, relay: nil, name: "Linux")
        var offline = RuntimeDownloadRoutes()
        offline.received(metadata("first", size: limit + 1), on: directOnly)
        offline.failed(range("first"), at: direct)
        #expect(offline.endpoint(for: range("first"), default: direct) == direct)
    }

    @Test func automaticOffersRequirePublicLiteralsAndExactRuntimePath() {
        let ipv6 = "http://[2606:4700:4700::1111]:38151/runtime"
        #expect(RuntimeDownloadRoutes.advertisedURL(ipv6)?.absoluteString == ipv6)
        for host in ["localhost", "127.0.0.1", "10.0.0.1", "192.168.1.2", "100.64.0.1", "169.254.169.254",
                     "[::1]", "[::ffff:127.0.0.1]", "[fd00::1]", "example.org", "user@1.1.1.1"] {
            #expect(RuntimeDownloadRoutes.advertisedURL("http://\(host):38151/runtime") == nil)
        }
        for value in [advertised + "?query", advertised + "#token", advertised + "/path",
                      "http://1.1.1.1:0/runtime", "file://1.1.1.1:38151/runtime"] {
            #expect(RuntimeDownloadRoutes.advertisedURL(value) == nil)
        }
    }
}

#if os(macOS)
extension RuntimeDownloadTests {
    /// The Linux fixture forwards its range-only port to Mac loopback. Restart
    /// the host without that listener after two chunks, keeping the relay alive.
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_DOWNLOAD_HANDOFF"] != nil))
    func linuxDownloadHandoff() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RXCODE_DOWNLOAD_HANDOFF"]))
        func waitFor(_ name: String) async throws -> String {
            let file = root.appending(component: name)
            for _ in 0..<200 {
                if let value = try? String(contentsOf: file, encoding: .utf8) {
                    return value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw URLError(.timedOut)
        }
        let client = RuntimeIdentity()
        try Data(client.id.utf8).write(to: root.appending(component: "public"), options: .atomic)
        let machine = ExecutionMachine(id: try await waitFor("paired"),
            direct: URL(string: "http://127.0.0.1:38151/runtime"),
            relay: URL(string: "ws://127.0.0.1:38152/ws"), name: "Linux")
        let directory = RuntimeDirectory { _ in client }
        let reply = try await directory.request(.link(id: project, folder: "demo"), on: machine)
        let workspace = try #require(reply.workspaces?.first)
        let file = try #require(RuntimeFileReference(machineID: machine.id, workspace: workspace, link: .init(path: "archive")))
        var routes: [String] = []
        let transfer = RuntimeFileTransfer(file) { command in
            if case .readRange = command, routes.count == 2 {
                try Data().write(to: root.appending(component: "restart"))
                _ = try await waitFor("restarted")
            }
            let reply = try await directory.request(command, on: machine)
            if case .readRange = command { routes.append(directory.routes[machine.id] ?? "missing") }
            return reply
        }
        let metadata = try await transfer.prepare(ranges: true)
        #expect(metadata.size == limit + 1)
        #expect(metadata.downloadURL == advertised)
        let url = try await transfer.download { _ in }
        #expect(routes.count == 51)
        #expect(routes.prefix(2).allSatisfy { $0 == "Direct" })
        #expect(routes.dropFirst(2).allSatisfy { $0 == "Encrypted relay" })
        #expect(try Data(contentsOf: url) == Data(repeating: 0, count: Int(limit)) + Data([7]))
        await transfer.clear()
    }
}
#endif
