import RxCodeCore
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct FlowcySandboxDetailView: View {
    let id: String
    let api: CloudAgentClient
    let tap: () -> Void
    let outcome: (Bool) -> Void
    let onChanged: () async -> Void

    @Environment(\.openURL) private var openURL
    @State private var session: SandboxSession?
    @State private var files: [SandboxOutputFile] = []
    @State private var logs: [SandboxLog] = []
    @State private var attempt = 0
    @State private var autoScroll = true
    @State private var live = false
    @State private var confirming = false
    @State private var action: String?
    @State private var actionError: String?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let session {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        metadata(session)
                        exportedFiles
                        terminal(session)
                    }
                    .padding()
                    .frame(maxWidth: 980)
                    .frame(maxWidth: .infinity)
                }
            } else if let loadError {
                ContentUnavailableView {
                    Label("Could Not Load Sandbox", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry", action: retry)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Loading Sandbox…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(ClaudeTheme.background)
        .navigationTitle(session.map(sandboxTitle) ?? "Sandbox")
        .disabled(action != nil)
        .overlay {
            if let action {
                ProgressView(action)
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .shadow(radius: 12)
            }
        }
        .alert("Terminate Sandbox?", isPresented: $confirming) {
            Button("Terminate", role: .destructive) { tap(); Task { await terminate() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops the running sandbox and any work in progress.")
        }
        .alert("Sandbox Action Failed", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("OK") { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .task(id: attempt) { await observe() }
    }

    private func metadata(_ session: SandboxSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            #if os(macOS)
            Text(sandboxTitle(session)).font(.title2.weight(.semibold))
            #endif
            HStack {
                sandboxBadge(sandboxLabel(session.status), color: sandboxStatusColor(session.status))
                sandboxBadge(sandboxProvider(session.provider), color: ClaudeTheme.textSecondary)
                Spacer()
                if session.isActive {
                    Button("Terminate", role: .destructive) { tap(); confirming = true }
                        .buttonStyle(.bordered)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                field("Session", session.id)
                field("Agent", session.agentName ?? session.agentId)
                field("Source", sandboxLabel(session.source))
                field("Runtime", session.runtime)
                field("Image", session.image)
                field("Provider ID", session.externalSandboxId)
                field("Conversation", session.conversationId)
                field("Started", sandboxDate(session.createdAt))
                field("Last Activity", session.lastActivityAt.map(sandboxDate))
                field("Finished", session.finishedAt.map(sandboxDate))
                field("Terminated", session.terminatedAt.map(sandboxDate))
                field("Duration", session.durationMs.map { "\($0.formatted()) ms" })
                field("Timeout", session.timeoutMs.map { "\($0.formatted()) ms" })
                field("Idle Timeout", session.idleTimeoutMs.map { "\($0.formatted()) ms" })
                field("Estimated Cost", session.estimatedCostUsd.map { $0.formatted(.currency(code: "USD").precision(.fractionLength(2...6))) })
                field("Exit Code", session.exitCode.map(String.init))
            }
            if !session.command.isEmpty {
                Text("Command").font(.subheadline.weight(.semibold))
                Text(session.command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
            if let error = session.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private func field(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            GridRow(alignment: .top) {
                Text(label).foregroundStyle(ClaudeTheme.textSecondary)
                Text(value).textSelection(.enabled)
            }
            .font(.subheadline)
        }
    }

    private var exportedFiles: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Exported Files").font(.headline)
            if files.isEmpty {
                Text("No exported files").foregroundStyle(ClaudeTheme.textSecondary)
            }
            ForEach(files) { file in
                HStack {
                    Image(systemName: "doc")
                    VStack(alignment: .leading) {
                        Text(file.filename)
                        Text([file.sizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) },
                              file.contentType, sandboxLabel(file.status)].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    Spacer()
                    if file.status == "uploaded" {
                        Button {
                            tap()
                            Task { await openFile(file) }
                        } label: {
                            Label("Download \(file.filename)", systemImage: "arrow.down.circle").labelStyle(.iconOnly)
                        }
                    }
                }
            }
        }
    }

    private func terminal(_ session: SandboxSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { logHeading; Spacer(); logControls(session) }
                VStack(alignment: .leading) { logHeading; logControls(session) }
            }
            if let loadError {
                HStack {
                    Text(loadError).font(.caption).foregroundStyle(.secondary)
                    Button("Retry", action: retry)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if logs.isEmpty {
                            if let stdout = session.stdout, !stdout.isEmpty { logLine("stdout", stdout) }
                            if let stderr = session.stderr, !stderr.isEmpty { logLine("stderr", stderr) }
                            if session.stdout?.isEmpty != false && session.stderr?.isEmpty != false {
                                Text(session.isActive ? "Waiting for logs" : "No logs recorded")
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                        }
                        ForEach(logs, id: \.seq) { log in logLine(log.stream, log.text) }
                        Color.clear.frame(height: 1).id("log-end")
                    }
                    .font(.system(.caption, design: .monospaced))
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(height: 300)
                .background(Color(red: 0.07, green: 0.09, blue: 0.12), in: RoundedRectangle(cornerRadius: 10))
                .onChange(of: logs.last?.seq, initial: true) { _, _ in
                    if autoScroll { proxy.scrollTo("log-end", anchor: .bottom) }
                }
                .onChange(of: autoScroll) { _, enabled in
                    if enabled { proxy.scrollTo("log-end", anchor: .bottom) }
                }
            }
        }
    }

    private var logHeading: some View {
        HStack {
            Text("Logs").font(.headline)
            if live { sandboxBadge("Live", color: .green) }
        }
    }

    private func logControls(_ session: SandboxSession) -> some View {
        HStack {
            Toggle("Auto-scroll", isOn: $autoScroll)
                .toggleStyle(.switch)
                .controlSize(.small)
                .onChange(of: autoScroll) { tap() }
            Button("Copy", systemImage: "doc.on.doc") { copyLogs(session) }
                .disabled(logs.isEmpty && session.stdout?.isEmpty != false && session.stderr?.isEmpty != false)
        }
        .font(.subheadline)
    }

    private func logLine(_ stream: String, _ text: String) -> some View {
        let color: Color = stream == "stderr" ? .orange : stream == "system" ? .cyan : .white
        let prefix = Text(verbatim: "[\(stream)] ").foregroundStyle(color.opacity(0.75))
        let content = Text(verbatim: text).foregroundStyle(color)
        return Text("\(prefix)\(content)")
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyLogs(_ session: SandboxSession) {
        let lines = logs.isEmpty
            ? [session.stdout.map { "[stdout] \($0)" }, session.stderr.map { "[stderr] \($0)" }].compactMap { $0 }
            : logs.map { "[\($0.stream)] \($0.text)" }
        let text = lines.joined(separator: "\n")
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
        outcome(true)
    }

    private func retry() {
        tap()
        attempt += 1
    }

    private func refreshDetail() async throws {
        let detail = try await api.sandbox(id: id)
        try Task.checkCancellation()
        session = detail.session
        files = detail.outputFiles
        var known = Set(logs.map(\.seq))
        logs += detail.logs.filter { known.insert($0.seq).inserted }
        logs.sort { $0.seq < $1.seq }
    }

    private func observe() async {
        loadError = nil
        live = false
        defer { if !Task.isCancelled { live = false } }
        do {
            try await refreshDetail()
            guard session?.isActive == true || logs.count >= 2000 else { return }
            var retries = 0
            while !Task.isCancelled {
                let after = logs.last?.seq ?? 0
                do {
                    live = session?.isActive == true
                    try await api.streamSandboxLogs(id: id, afterSeq: after) { event in
                        await receive(event)
                    }
                    try Task.checkCancellation()
                    guard session?.isActive == false else { throw URLError(.networkConnectionLost) }
                    // Flowcy sends a bounded log batch even for completed sessions.
                    if (logs.last?.seq ?? 0) == after {
                        try await refreshDetail()
                        await onChanged()
                        return
                    }
                    retries = 0
                } catch {
                    try Task.checkCancellation()
                    live = false
                    if retries == 3 { throw error }
                    try await Task.sleep(for: .seconds(1 << retries))
                    retries += 1
                }
            }
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func receive(_ event: SandboxLogEvent) {
        guard !Task.isCancelled else { return }
        switch event {
        case .log(let log):
            if log.seq > (logs.last?.seq ?? 0) { logs.append(log) }
        case .status(let update):
            if session?.isActive == true { session?.apply(update) }
        case .done(let status): session?.status = status
        }
    }

    private func terminate() async {
        guard action == nil, session?.isActive == true else { return }
        action = "Terminating Sandbox…"
        defer { action = nil }
        do {
            #if os(macOS)
            let reason = "Terminated from RxCode Desktop"
            #else
            let reason = "Terminated from RxCode Mobile"
            #endif
            session = try await api.terminateSandbox(id: id, reason: reason)
            attempt += 1
            outcome(true)
            action = nil
            await onChanged()
        } catch {
            actionError = error.localizedDescription
            outcome(false)
        }
    }

    private func openFile(_ file: SandboxOutputFile) async {
        guard action == nil else { return }
        action = "Preparing Download…"
        defer { action = nil }
        do {
            let url = try await api.attachmentDownloadURL(id: file.id)
            openURL(url) { accepted in
                if !accepted { actionError = "The download could not be opened." }
                outcome(accepted)
            }
        } catch {
            actionError = error.localizedDescription
            outcome(false)
        }
    }
}
