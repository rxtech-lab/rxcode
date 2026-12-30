#if os(macOS) && DEBUG
import AppKit
import SwiftTerm
import SwiftUI
import Testing
@testable import RxCodeChatKit

/// Lays the pages out in a window. Set `RXCODE_TERMINAL_CAPTURE` to a folder to keep the pictures.
@MainActor struct AgentTerminalVisualTests {
    @Test(arguments: ["password", "choice", "sign-in", "live", "cards"]) func page(name: String) async throws {
        let view = switch name {
        case "password": AnyView(AgentTerminalSample.sheet(AgentTerminalSample.password))
        case "choice": AnyView(AgentTerminalSample.sheet(AgentTerminalSample.choice))
        case "sign-in": AnyView(AgentTerminalSample.sheet(AgentTerminalSample.signIn))
        case "live": AnyView(AgentTerminalSample.sheet(AgentTerminalSample.takeover))
        default: AnyView(AgentTerminalSample.cards().frame(width: 460))
        }
        let host = NSHostingController(rootView: view.background(.background))
        let window = NSWindow(contentViewController: host)
        window.styleMask = name == "cards" ? .borderless : [.titled, .fullSizeContentView]
        window.setContentSize(name == "cards" ? host.view.fittingSize : NSSize(width: 620, height: 640))
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        // This window is never on screen.
        Self.terminal(in: host.view)?.suspendsRenderingWhenNotVisible = false
        try await Task.sleep(for: .milliseconds(900))
        let frame = try #require(window.contentView?.superview)
        frame.layoutSubtreeIfNeeded()
        #expect(host.view.fittingSize.width <= 620)
        if name == "live" {
            let screen: TerminalView = try #require(Self.terminal(in: host.view))
            #expect(screen.visibleRowsText(0..<5).contains { $0.contains("Frankfurt") })
        }
        guard let folder = ProcessInfo.processInfo.environment["RXCODE_TERMINAL_CAPTURE"] else { return }
        if name != "cards" {
            let shot = Process()
            shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = ["-x", "-o", "-l\(window.windowNumber)", folder + "/" + name + ".png"]
            try shot.run()
            while shot.isRunning { try await Task.sleep(for: .milliseconds(50)) }
            return
        }
        let picture = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    private static func terminal(in view: NSView) -> TerminalView? {
        if let found = view as? TerminalView { return found }
        for child in view.subviews { if let found = terminal(in: child) { return found } }
        return nil
    }
}
#endif
