import RuntimeProtocol
import SwiftUI
@preconcurrency import SwiftTerm

/// Polls contain a rolling snapshot. Feed each byte only once so cursor moves,
/// alternate screens and partial escape sequences survive between responses.
struct LoginTerminalOutput {
    private var position = 0
    private var previous = Data()

    mutating func update(_ prompt: RuntimeLoginPrompt) -> ArraySlice<UInt8> {
        let bytes = Data(prompt.output.utf8)
        let end = max(bytes.count, prompt.outputByteCount ?? bytes.count)
        let count = end - position
        let contiguous = prompt.outputByteCount != nil || bytes.starts(with: previous)
        previous = prompt.outputByteCount == nil ? bytes : Data()
        defer { position = end }
        guard contiguous, (0...bytes.count).contains(count) else {
            return ([0x1b, 0x63] + Array(bytes))[...]
        }
        return Array(bytes.suffix(count))[...]
    }
}

struct RuntimeLoginTerminal {
    let prompt: RuntimeLoginPrompt
    let send: (Data) -> Void
    let resize: (RuntimeTerminalSize) -> Void
    let openLink: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: TerminalViewDelegate {
        private var parent: RuntimeLoginTerminal
        private var output = LoginTerminalOutput()

        init(_ parent: RuntimeLoginTerminal) { self.parent = parent }

        func update(_ view: TerminalView, parent: RuntimeLoginTerminal) {
            self.parent = parent
            // SwiftUI can deliver the first prompt before the terminal has a grid.
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                #if os(iOS)
                view.layoutIfNeeded()
                #endif
                let bytes = output.update(self.parent.prompt)
                if !bytes.isEmpty { view.feed(byteArray: bytes) }
            }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            guard !data.isEmpty else { return }
            parent.send(Data(data))
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard newCols > 0, newRows > 0 else { return }
            DispatchQueue.main.async { [weak self] in
                self?.parent.resize(.init(columns: newCols, rows: newRows))
            }
        }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = parent.prompt.links.first(where: { $0.absoluteString == link }) {
                parent.openLink(url)
            }
        }

        func clipboardCopy(source: TerminalView, content: Data) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

#if os(macOS)
extension RuntimeLoginTerminal: NSViewRepresentable {
    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.nativeForegroundColor = .textColor
        view.nativeBackgroundColor = .textBackgroundColor
        view.terminalDelegate = context.coordinator
        DispatchQueue.main.async { [weak view] in
            view?.window?.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        context.coordinator.update(view, parent: self)
    }
}
#else
extension RuntimeLoginTerminal: UIViewRepresentable {
    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.contentMode = .redraw
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.isSecureTextEntry = true
        view.nativeForegroundColor = .label
        view.nativeBackgroundColor = .systemBackground
        view.terminalDelegate = context.coordinator
        DispatchQueue.main.async { [weak view] in
            _ = view?.becomeFirstResponder()
        }
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        context.coordinator.update(view, parent: self)
    }
}
#endif

extension SwiftUI.Color {
    static var loginTerminalBackground: SwiftUI.Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }
}
