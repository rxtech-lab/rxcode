#if os(macOS)
import AppKit
import RuntimeProtocol
import RxCodeCore
import SwiftUI
import Testing
@testable import RxCodeChatKit

@MainActor
struct GitSignInTests {
    private let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")

    @Test func refusedCloneOpensSignIn() async throws {
        var commands: [RuntimeCommand] = []
        let project = Project(name: "demo", path: "/tmp/demo", gitHubRepo: "owner/demo", cloudId: "demo-board")
        let view = RuntimeLink(machine: machine, project: project) { command, _ in
            commands.append(command)
            throw GitAccessRequired(access: .init(host: "github.com", usesSSH: false))
        }
        try await present(view, name: "git-token") { sheet in
            try confirm(sheet)
            try await wait { !commands.isEmpty }
        }
        #expect(commands.count == 1)
        guard case .clone(project.id, "https://github.com/owner/demo", "demo", nil, nil, "demo-board") = commands.first else {
            Issue.record("Unexpected command")
            return
        }
    }

    @Test func showsRuntimeKey() async throws {
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExample rxcode@build"
        let view = NavigationStack {
            GitSignIn(access: .init(host: "github.com", publicKey: key, usesSSH: true),
                      machineName: machine.name, busy: false) { _ in }
        }
        try await present(view.runtimeSize(), name: "git-key") { _ in }
    }

    private func present(_ view: some View, name: String, _ body: (NSWindow) async throws -> Void) async throws {
        let host = NSHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) { view })
        let window = NSWindow(contentViewController: host)
        window.setContentSize(CGSize(width: 820, height: 760))
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await wait { window.attachedSheet != nil }
        try await Task.sleep(for: .milliseconds(450))
        let sheet = try #require(window.attachedSheet)
        try await body(sheet)
        guard let path = ProcessInfo.processInfo.environment["RXCODE_RUNTIME_CAPTURE"] else { return }
        try await Task.sleep(for: .milliseconds(600))
        let frame = try #require(sheet.contentView?.superview)
        let rep = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path).appendingPathComponent("\(name).png"))
    }

    /// Return presses the sheet's confirmation button.
    private func confirm(_ window: NSWindow) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        #expect(window.performKeyEquivalent(with: event))
    }

    private func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out")
    }
}
#endif
