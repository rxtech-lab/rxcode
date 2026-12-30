import Foundation
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeInviterTests {
    /// Stands in for a runtime. Each pause between polls advances a fake clock by a minute.
    @MainActor final class Server {
        var machine = ExecutionMachine(
            id: RuntimeIdentity().id, direct: nil, relay: URL(string: "wss://relay.example/ws"), name: "server")
        var time = Date()
        var issued: [RuntimeInvitation] = []
        var polls: [Result<String?, Error>] = [.success(nil)]
        var confirmations: [Result<Void, Error>] = [.success(())]
        var confirmed: [String] = []
        var agentAccess = false
        var cancelled: [UUID] = []

        func inviter(onPause: @escaping () throws -> Void = {}) -> RuntimeInviter {
            RuntimeInviter(
                machine: machine, request: { try self.answer($0) }, pause: { try onPause(); self.time += 60 },
                now: { self.time })
        }

        private func next<T>(_ replies: inout [Result<T, Error>]) throws -> T {
            try (replies.count > 1 ? replies.removeFirst() : replies[0]).get()
        }

        private func answer(_ command: RuntimeCommand) throws -> RuntimeReply {
            var reply = RuntimeReply()
            guard case .invite(let action) = command else { throw RuntimeFailure("Unexpected command") }
            switch action {
            case .open(let direct, let relay):
                let token = RuntimeInvitation(runtime: machine.id, direct: direct, relay: relay, now: time)
                issued.append(token)
                reply.invitation = token
            case .poll(let id):
                #expect(id == issued.last?.id)
                reply.code = try next(&polls)
            case .confirm(let id, let code), .confirmWithAgents(let id, let code):
                if case .confirmWithAgents = action { agentAccess = true }
                #expect(id == issued.last?.id)
                confirmed.append(code)
                try next(&confirmations)
            case .cancel(let id): cancelled.append(id)
            }
            return reply
        }
    }

    private let lost = URLError(.timedOut)

    @Test func cameraAndLegacyLinksOpenTheSameInvitation() throws {
        let machine = Server().machine
        let invitation = RuntimeInvitation(runtime: machine.id, direct: nil, relay: machine.relay)
        let camera = try invitation.link()
        let prefix = "https://code.rxlab.app/pair#runtime="
        #expect(camera.hasPrefix(prefix))
        let legacy = "https://www.flowcy.dev/pair/runtime#" + camera.dropFirst(prefix.count)
        for link in [camera, legacy] {
            let url = try #require(URL(string: link))
            #expect(url.query == nil)
            #expect(RuntimePairingLink(url) != nil)
            let parsed = try RuntimeInvitation.parse(link)
            #expect(parsed.id == invitation.id)
            #expect(parsed.displayName == nil)
        }
        for link in ["https://code.rxlab.app/pair?token=mac", "https://example.org/pair#runtime=other",
                     prefix + String(repeating: "x", count: 4096)] {
            let url = try #require(URL(string: link))
            #expect(RuntimePairingLink(url) == nil)
            #expect(throws: (any Error).self) { try RuntimeInvitation.parse(link) }
        }
    }

    @Test func macNameSeedsThePairedRuntimeUntilRenamedLocally() async throws {
        let server = Server()
        server.machine.customName = "Studio 🐧"
        server.polls = [.success("123456")]
        var link: String?
        weak var current: RuntimeInviter?
        let inviter = server.inviter {
            if case .code(let value, _) = current?.phase { link = value }
        }
        current = inviter
        await inviter.run()
        let token = try RuntimeInvitation.parse(#require(link))
        let original = try #require(server.issued.first)
        #expect(token.displayName == server.machine.customName)
        #expect(token.id == original.id)
        let device = RuntimeIdentity().id
        #expect(original.verify(token.proof(for: device), device: device, now: .now))
        #expect(original.confirmation(for: device) == token.confirmation(for: device))

        let suite = "PairedRuntimeName.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let host = ExecutionMachine(id: token.runtime, direct: token.direct, relay: token.relay, name: "Linux")
        try directory.recordContact(with: host, hostName: "ubuntu-01", pairingName: token.displayName)
        let paired = try #require(RuntimeDirectory(defaults: defaults).machines.first)
        #expect(paired.name == "Studio 🐧")
        #expect(paired.hostName == "ubuntu-01")
        try directory.rename(host.id, to: "Mobile")
        try directory.recordContact(with: host, hostName: "ubuntu-02", pairingName: token.displayName)
        #expect(RuntimeDirectory(defaults: defaults).machines.first?.name == "Mobile")
        try directory.rename(host.id, to: "ubuntu-02")
        try directory.recordContact(with: paired, hostName: "ubuntu-03")
        #expect(directory.machines.first?.name == "ubuntu-03")
    }

    @Test func waitsForAScanThenApproves() async throws {
        let server = Server()
        server.polls = [.success(nil), .failure(lost), .success("123456")]
        let inviter = server.inviter()
        await inviter.run()
        #expect(inviter.phase == .approve("123456"))
        #expect(server.issued.count == 1)
        #expect(server.issued.first?.relay == server.machine.relay)
        #expect(server.confirmed.isEmpty)
        await inviter.approve()
        #expect(inviter.phase == .done)
        #expect(!server.agentAccess)
        await inviter.cancel()
        #expect(server.cancelled.isEmpty)
    }

    @Test func optsInToAgentManagementAtApproval() async throws {
        let server = Server()
        server.polls = [.success("123456")]
        let inviter = server.inviter()
        await inviter.run()
        await inviter.approve(manageAgents: true)
        #expect(server.agentAccess && inviter.phase == .done)
    }

    @Test func replacesAnExpiredCode() async throws {
        let server = Server()
        server.polls = Array(repeating: .success(nil), count: 5) + [.success("123456")]
        let inviter = server.inviter()
        await inviter.run()
        #expect(server.issued.count == 2)
        #expect(inviter.phase == .approve("123456"))
    }

    @Test func retriesALostApprovalOnce() async throws {
        let server = Server()
        server.polls = [.success("123456")]
        server.confirmations = [.failure(lost), .success(())]
        let inviter = server.inviter()
        await inviter.run()
        await inviter.approve()
        #expect(server.confirmed == ["123456", "123456"])
        #expect(inviter.phase == .done)
    }

    @Test func reportsFailuresAndCancelsUnusedCodes() async throws {
        let server = Server()
        server.polls = [.failure(RuntimeFailure("Gone")), .success("123456")]
        let inviter = server.inviter()
        await inviter.run()
        #expect(inviter.phase == .failed("Gone"))
        await inviter.run()
        #expect(inviter.phase == .approve("123456"))
        await inviter.cancel()
        #expect(server.cancelled == [try #require(server.issued.last?.id)])
        await inviter.approve()
        #expect(server.confirmed.isEmpty)
    }
}

#if os(macOS)
import RxMobilePairingUI
import SwiftUI

@MainActor @Test func runtimeInviteViews() async throws {
    let token = RuntimeInvitation(
        runtime: RuntimeIdentity().id, direct: URL(string: "http://192.168.100.108:38151/runtime"),
        relay: URL(string: "wss://relaycode.rxlab.app/ws"))
    let link = try token.link(displayName: "Home Server")
    for scheme in [ColorScheme.light, .dark] {
        let image = try await render(.code(link: link, expires: token.expires), "invite-code", scheme)
        // The code must survive the sheet's own scaling and background.
        #expect(BridgeQRCode.decode(cgImage: image) == link)
        _ = try await render(.approve("042917"), "invite-approve", scheme)
        _ = try await render(.done, "invite-done", scheme)
        for invites in [true, nil] {
            let status = RuntimeStatus(
                name: "ubuntu-01", system: "Ubuntu 26.04", architecture: "arm64", version: "0.1.6", cores: 4,
                memory: 8_326_000_000, uptime: 86400, availableDisk: nil, active: 0, pending: 0, installed: [],
                permissions: Set(RuntimePermission.allCases), lingers: true, invites: invites)
            let overview = NavigationStack {
                MachineOverview(
                    machine: .init(id: "fixture", direct: nil, relay: nil, name: "Home Server"),
                    status: status, route: "Encrypted relay", invite: {})
            }
            _ = try await render(
                overview, CGSize(width: 620, height: 980), invites == nil ? "invite-row-old" : "invite-row", scheme)
        }
    }
}

@MainActor private func render(
    _ phase: RuntimeInviter.Phase, _ name: String, _ scheme: ColorScheme
) async throws -> CGImage {
    try await render(
        RuntimeInviteContent(machine: "Home Server", phase: phase), CGSize(width: 480, height: 520), name, scheme)
}

@MainActor private func render(
    _ view: some View, _ size: CGSize, _ name: String, _ scheme: ColorScheme
) async throws -> CGImage {
    let host = NSHostingView(
        rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(
        contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: size), styleMask: [.titled],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    window.contentView = host
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(400))
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    if let path = ProcessInfo.processInfo.environment["RXCODE_RUNTIME_CAPTURE"] {
        let file = "\(name)-\(scheme == .dark ? "dark" : "light").png"
        try rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path).appendingPathComponent(file))
    }
    return try #require(rep.cgImage)
}
#endif
