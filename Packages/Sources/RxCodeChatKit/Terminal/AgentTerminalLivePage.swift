import RuntimeProtocol
import SwiftUI
@preconcurrency import SwiftTerm

/// The live terminal. The user and the agent work in the same one.
struct AgentTerminalLivePage: View {
    @Environment(\.dismiss) private var dismiss
    let model: AgentTerminals
    let id: UUID
    let isRoot: Bool
    let showRequest: () -> Void
    @State private var screen = AgentTerminalScreen()
    @State private var isReconnecting = false
    @State private var confirmsEnd = false
    @State private var isAnswering = false
    @State private var failure: String?
    /// The agent's own layout, restored when nobody watches anymore.
    @State private var original: RuntimeTerminalSize?

    private var terminal: RuntimeTerminal? { model[id] }

    var body: some View {
        AgentTerminalView(screen: screen, isEnded: terminal?.ended == true)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.loginTerminalBackground)
            .privacySensitive()
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .overlay(alignment: .top) {
                if isReconnecting {
                    Label { Text("Reconnecting…", bundle: .module) } icon: { ProgressView().controlSize(.small) }
                        .font(.callout)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: .capsule)
                        .padding(.top, 10)
                }
            }
            .navigationTitle(Text(verbatim: terminal?.title ?? ""))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: isRoot ? .cancellationAction : .confirmationAction) {
                    Button { dismiss() } label: { Text("Close", bundle: .module) }
                }
                if terminal?.ended == false {
                    ToolbarItem(placement: .destructiveAction) {
                        Button(role: .destructive) { confirmsEnd = true } label: { Text("End", bundle: .module) }
                    }
                }
            }
            .confirmationDialog(Text("End this terminal?", bundle: .module), isPresented: $confirmsEnd, titleVisibility: .visible) {
                Button(role: .destructive) { run { _ = try await model.perform(.close(id)) } } label: {
                    Text("End Terminal", bundle: .module)
                }
                Button(role: .cancel) {} label: { Text("Cancel", bundle: .module) }
            } message: {
                Text("The program stops, and the agent is told that it ended.", bundle: .module)
            }
            .alert(Text("The terminal did not respond", bundle: .module),
                   isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
            } message: { Text(verbatim: failure ?? "") }
            .sensoryFeedback(.impact(weight: .light), trigger: isAnswering) { $1 }
            .task { await follow() }
            .onDisappear {
                guard let original, terminal?.ended == false else { return }
                Task { _ = try? await model.perform(.resize(id, original)) }
            }
    }

    @ViewBuilder private var footer: some View {
        if let request = terminal?.request {
            VStack(alignment: .leading, spacing: 10) {
                MarkdownContentView(text: request.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    if request.kind == .takeover {
                        Button { answer(request, .declined) } label: { Text("Decline", bundle: .module) }
                        Spacer()
                        Button { answer(request, .done) } label: { Text("I’m Done", bundle: .module) }
                            .buttonStyle(.borderedProminent)
                    } else if isRoot {
                        Spacer()
                        Button(action: showRequest) { Text("Answer", bundle: .module) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .disabled(isAnswering)
            }
            .padding(14)
            .background(.bar)
        } else if let terminal, terminal.ended {
            Text(terminal.exitCode == 0 ? "This terminal has finished."
                : "This terminal ended with code \(Int(terminal.exitCode ?? -1)).", bundle: .module)
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(10)
                .background(.bar)
        }
    }

    private func answer(_ request: RuntimeTerminalRequest, _ answer: RuntimeTerminalAnswer) {
        isAnswering = true
        run {
            defer { isAnswering = false }
            // What the user typed must arrive before the agent continues.
            await screen.flush()
            try await model.answer(request, in: id, answer)
            if isRoot { dismiss() }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task { do { try await action() } catch { failure = error.localizedDescription } }
    }

    private func follow() async {
        original = terminal?.size
        screen.send = { data in _ = try await model.perform(.input(id, data)) }
        screen.resize = { size in _ = try? await model.perform(.resize(id, size)) }
        // Programs redraw for this device's size before the first screen arrives.
        for _ in 0..<20 where !screen.isReady { try? await Task.sleep(for: .milliseconds(25)) }
        if let size = screen.size { await screen.resize(size) }
        var offset = 0
        while !Task.isCancelled {
            do {
                let reply = try await model.perform(.output(id, after: offset, wait: offset > 0))
                guard !Task.isCancelled else { return }
                if let output = reply.output, !output.isEmpty { screen.feed(output) }
                offset = reply.offset ?? offset
                if let terminal = reply.terminals.first {
                    model.update(terminal)
                    if terminal.ended, reply.output?.isEmpty != false { return }
                }
                isReconnecting = false
            } catch {
                guard !Task.isCancelled else { return }
                isReconnecting = true
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// Connects the terminal view to the host. Input stays in order.
@MainActor final class AgentTerminalScreen {
    weak var view: TerminalView?
    var send: (Data) async throws -> Void = { _ in }
    var resize: (RuntimeTerminalSize) async -> Void = { _ in }
    private(set) var size: RuntimeTerminalSize?
    var isReady: Bool { view != nil && size != nil }
    private var pending = Data()
    private var sending: Task<Void, Never>?

    func feed(_ data: Data) { view?.feed(byteArray: Array(data)[...]) }

    func type(_ data: Data) {
        guard !Self.isAutomaticReply(data) else { return }
        pending.append(data)
        guard sending == nil else { return }
        sending = Task {
            while !pending.isEmpty {
                let part = Data(pending.prefix(16_384))
                pending.removeFirst(part.count)
                try? await send(part)
            }
            sending = nil
        }
    }

    func flush() async { await sending?.value }

    func changeSize(_ size: RuntimeTerminalSize) {
        guard size != self.size else { return }
        let isFirst = self.size == nil
        self.size = size
        // The page sends the first size itself, before it reads the screen.
        if !isFirst { Task { if self.size == size { await resize(size) } } }
    }

    /// Terminal views answer queries from the program, but the host has already
    /// answered them. A second answer would appear as typed text.
    nonisolated static func isAutomaticReply(_ data: Data) -> Bool {
        let bytes = Array(data)
        guard bytes.count > 2, bytes[0] == 0x1b else { return false }
        // Colors, clipboard and terminal versions.
        if bytes[1] == UInt8(ascii: "]") || bytes[1] == UInt8(ascii: "P") || bytes[1] == UInt8(ascii: "_") { return true }
        guard bytes[1] == UInt8(ascii: "["), let final = bytes.last else { return false }
        let body = bytes[2..<(bytes.count - 1)]
        // Cursor position, attributes, status, modes, keyboard flags and window size.
        guard body.allSatisfy({ (0x20...0x3f).contains($0) }) else { return false }
        switch final {
        case UInt8(ascii: "c"), UInt8(ascii: "n"), UInt8(ascii: "y"), UInt8(ascii: "t"): return true
        // Also matches F3 with a modifier, which looks the same as a cursor position.
        case UInt8(ascii: "R"): return !body.isEmpty
        case UInt8(ascii: "u"): return body.first == UInt8(ascii: "?")
        default: return false
        }
    }
}

struct AgentTerminalView {
    let screen: AgentTerminalScreen
    let isEnded: Bool

    func makeCoordinator() -> Coordinator { Coordinator(screen) }

    final class Coordinator: TerminalViewDelegate {
        let screen: AgentTerminalScreen
        init(_ screen: AgentTerminalScreen) { self.screen = screen }

        func send(source: TerminalView, data: ArraySlice<UInt8>) { screen.type(Data(data)) }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard newCols >= 20, newRows >= 5 else { return }
            screen.changeSize(.init(columns: newCols, rows: newRows))
        }
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link), LoopbackRedirect.isSignInPage(url) else { return }
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
        }
        func clipboardCopy(source: TerminalView, content: Data) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    private func make(_ context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        screen.view = view
        return view
    }
}

#if os(macOS)
extension AgentTerminalView: NSViewRepresentable {
    func makeNSView(context: Context) -> TerminalView {
        let view = make(context)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        applyColors(to: view, context)
        DispatchQueue.main.async { [weak view] in view?.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) { applyColors(to: view, context) }

    /// The terminal keeps the colors it is given, so they must match the sheet's appearance.
    private func applyColors(to view: TerminalView, _ context: Context) {
        let foreground = NSColor(cgColor: SwiftUI.Color(nsColor: .textColor).resolve(in: context.environment).cgColor)
        let background = NSColor(cgColor: SwiftUI.Color(nsColor: .textBackgroundColor).resolve(in: context.environment).cgColor)
        if let foreground, view.nativeForegroundColor != foreground { view.nativeForegroundColor = foreground }
        if let background, view.nativeBackgroundColor != background { view.nativeBackgroundColor = background }
    }
}
#else
extension AgentTerminalView: UIViewRepresentable {
    func makeUIView(context: Context) -> TerminalView {
        let view = make(context)
        view.contentMode = .redraw
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        // Keeps typed passwords out of keyboard suggestions.
        view.isSecureTextEntry = true
        applyColors(to: view, context)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        applyColors(to: view, context)
        if isEnded, view.isFirstResponder { _ = view.resignFirstResponder() }
    }

    /// The terminal keeps the colors it is given, so they must match the sheet's appearance.
    private func applyColors(to view: TerminalView, _ context: Context) {
        let foreground = UIColor(cgColor: SwiftUI.Color(uiColor: .label).resolve(in: context.environment).cgColor)
        let background = UIColor(cgColor: SwiftUI.Color(uiColor: .systemBackground).resolve(in: context.environment).cgColor)
        if view.nativeForegroundColor != foreground { view.nativeForegroundColor = foreground }
        if view.nativeBackgroundColor != background { view.nativeBackgroundColor = background }
    }
}
#endif
