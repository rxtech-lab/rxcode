import AppKit
import SwiftUI

struct GitFileSelectAllRequest: Equatable {
    weak var table: NSTableView?
}

/// Intercept Select All before AppKit applies it to the sidebar or history list.
struct GitFileSelectAllMonitor: NSViewRepresentable {
    let store: GitWorkflowStore

    func makeNSView(context: Context) -> MonitorView {
        MonitorView(store: store)
    }

    func updateNSView(_ view: MonitorView, context: Context) {}

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class MonitorView: NSView {
        private let store: GitWorkflowStore
        private var monitor: Any?

        init(store: GitWorkflowStore) {
            self.store = store
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, window.attachedSheet == nil,
                      event.charactersIgnoringModifiers?.lowercased() == "a",
                      event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else { return event }
                if let editor = window.firstResponder as? NSTextView, editor.isEditable { return event }
                guard store.operation == nil else { return nil }
                let table = store.selection == .localChanges ? window.firstResponder as? NSTableView : nil
                if store.selection != .localChanges { store.selection = .localChanges }
                store.selectAllFilesRequest = GitFileSelectAllRequest(table: table)
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
