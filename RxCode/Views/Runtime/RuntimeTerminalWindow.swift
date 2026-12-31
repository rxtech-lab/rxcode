import RxCodeCore
import SwiftUI

/// A runtime shell outlives the settings sheet that launched it.
@MainActor
final class RuntimeTerminalWindow: NSObject, NSWindowDelegate {
    private static var active: [UUID: RuntimeTerminalWindow] = [:]
    private let id = UUID()
    private let process = TerminalProcess()
    private var disconnect: (@MainActor () -> Void)?
    private let window = NSWindow(
        contentRect: .zero,
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false)

    @discardableResult
    static func open(
        machine: String, executable: String = "/usr/bin/ssh", arguments: [String],
        disconnect: @escaping @MainActor () -> Void
    ) -> NSWindow {
        let owner = RuntimeTerminalWindow()
        owner.disconnect = disconnect
        active[owner.id] = owner
        let window = owner.window
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.title = String(localized: "SSH — \(machine)")
        window.contentViewController = NSHostingController(rootView:
            EmbeddedTerminalView(
                executable: executable, arguments: arguments,
                onProcessTerminated: { [weak owner] _ in
                    Task { @MainActor in owner?.endSession() }
                },
                process: owner.process
            )
            .padding(16)
            .frame(minWidth: 600, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
            .background(ClaudeTheme.codeBackground)
        )
        window.setContentSize(NSSize(width: 900, height: 600))
        window.delegate = owner
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func endSession() {
        disconnect?()
        disconnect = nil
    }

    func windowWillClose(_ notification: Notification) {
        process.terminate()
        endSession()
        Self.active[id] = nil
    }
}
