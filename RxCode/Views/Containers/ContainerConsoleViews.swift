import RxCodeCore
import SwiftUI

struct ContainerLogs: View {
    @Environment(ContainersModel.self) private var model: ContainersModel?
    let item: ManagedContainerInfo
    @Bindable var inspection: ContainerInspection
    @State private var output = ""
    @State private var issue: String?
    @State private var connected = false
    @State private var reload = UUID()

    private var isRemote: Bool { model?.isRemote == true }

    private var displayed: String {
        guard !inspection.logQuery.isEmpty else { return output }
        return output.split(separator: "\n").filter { $0.localizedCaseInsensitiveContains(inspection.logQuery) }.joined(separator: "\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ContainerSearch(prompt: "Filter logs", query: $inspection.logQuery)
                if !isRemote {
                    Picker("Source", selection: $inspection.bootLogs) {
                        Text("Process").tag(false)
                        Text("Boot").tag(true)
                    }.labelsHidden().fixedSize()
                }
                Toggle("Scroll to end", systemImage: "arrow.down.to.line", isOn: $inspection.followLogs)
                    .toggleStyle(.button).labelStyle(.iconOnly).help("Scroll to end")
                Button(isRemote ? "Refresh" : "Reconnect", systemImage: "arrow.clockwise") { reload = UUID() }.labelStyle(.iconOnly)
                ContainerCopy(label: "Copy", value: displayed).labelStyle(.iconOnly).help("Copy Logs").disabled(displayed.isEmpty)
            }.padding()
            ClaudeThemeDivider()
            ScrollViewReader { reader in
                ScrollView {
                    Text(verbatim: displayed).font(.body.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeTheme.codeBackground)
                .overlay {
                    if displayed.isEmpty {
                        ContentUnavailableView(inspection.logQuery.isEmpty ? "No Log Output" : "No Matching Lines", systemImage: "text.alignleft")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .onChange(of: output) { if inspection.followLogs { reader.scrollTo("end") } }
                .onChange(of: inspection.followLogs) { if inspection.followLogs { reader.scrollTo("end") } }
            }
            ClaudeThemeDivider()
            HStack {
                Circle().fill(connected ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary).frame(width: 7, height: 7)
                Text(issue ?? (connected ? "Live" : "End of logs"))
                Spacer()
                Text("Last 500 lines at connection · 256 KiB buffer")
            }.font(.caption).foregroundStyle(ClaudeTheme.textSecondary).padding(12)
        }
        .task(id: "\(model?.target.machineID ?? "local")-\(item.targetID)-\(item.running)-\(inspection.bootLogs)-\(reload)") {
            output = ""
            issue = nil
            connected = item.running && !isRemote
            defer { if !Task.isCancelled { connected = false } }
            do {
                if let model, model.isRemote {
                    let text = try await model.fetchLogs(for: item)
                    guard !Task.isCancelled else { return }
                    output = text
                } else {
                    let args = try ContainerConsole.logs(item.id, follow: item.running, boot: inspection.bootLogs)
                    for try await data in ContainerConsole.stream(args) {
                        guard !Task.isCancelled else { break }
                        output = String(decoding: data, as: UTF8.self)
                        try? await Task.sleep(for: .milliseconds(180))
                    }
                }
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}

@MainActor @Observable
final class ContainerShell {
    var executable = "/bin/sh"
    var process = TerminalProcess()
    var session = UUID()
    var exitCode: Int32?

    func reconnect() {
        process.terminate()
        process = TerminalProcess()
        exitCode = nil
        session = UUID()
    }
}

struct ContainerExec: View {
    let id: String
    @Bindable var connection: ContainerShell

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Shell", selection: $connection.executable) {
                    ForEach(["/bin/sh", "/bin/bash", "/bin/ash", "/bin/zsh"], id: \.self) { Text($0) }
                }.fixedSize()
                Spacer()
                if let exitCode = connection.exitCode {
                    Text("Exit \(exitCode)").foregroundStyle(ClaudeTheme.textSecondary)
                    Button("Reconnect") { connection.reconnect() }
                } else {
                    Button("Disconnect") { connection.process.terminate(); connection.exitCode = -1 }
                }
            }.padding()
            ClaudeThemeDivider()
            if connection.process.terminated {
                ContentUnavailableView("Disconnected", systemImage: "terminal")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let args = try? ContainerConsole.exec(id, shell: connection.executable) {
                let current = connection.session
                EmbeddedTerminalView(executable: AppleContainerRuntime.executable, arguments: args,
                                     onProcessTerminated: { [weak connection] code in
                    Task { @MainActor in
                        if connection?.session == current { connection?.exitCode = code }
                    }
                }, process: connection.process)
                .id(current)
            } else {
                ContentUnavailableView("Invalid Container ID", systemImage: "terminal")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: connection.executable) { connection.reconnect() }
    }
}
