import AppKit
import RxCodeCore
import SwiftUI

/// Service controls are part of the selected terminal, so changing tabs also
/// switches the URLs, direct links and recovery actions.
struct RunServiceURLView: View {
    let task: RunTask
    let rerun: () -> Void
    @State private var copied: URL?

    var body: some View {
        if task.detecting || task.problem != nil || !task.endpoints.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if let problem = task.problem {
                    notice(problem)
                } else if task.detecting {
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.mini)
                        Text(task.endpoints.isEmpty ? "Looking for a local HTTP service…" : "Waiting for the service to reconnect…")
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                } else {
                    ForEach(task.endpoints) { endpoint in
                        if endpoint.url != nil || !task.status.isTerminal { row(endpoint) }
                    }
                    if let issue = task.routingIssue, !task.status.isTerminal {
                        HStack {
                            notice(issue)
                            Spacer(minLength: 2)
                            Button("Retry") { task.retryRouting = true }
                                .controlSize(.small)
                        }
                    } else if task.hostRejected, !task.status.isTerminal {
                        notice("The server may be blocking this hostname. Allow it or enable Rewrite Host to localhost in Run Configuration.")
                    }
                }
            }
            .font(.system(size: ClaudeTheme.size(11)))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) { Rectangle().fill(ClaudeTheme.divider).frame(height: 0.5) }
            .overlay(alignment: .trailing) {
                if copied != nil {
                    Label("Copied", systemImage: "checkmark")
                        .font(.caption).padding(6)
                        .background(.regularMaterial, in: Capsule()).padding(.trailing, 8)
                        .allowsHitTesting(false)
                }
            }
            .task(id: copied) {
                guard copied != nil else { return }
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { copied = nil }
            }
        }
    }

    private func notice(_ message: String) -> some View {
        Label {
            Text(message).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(ClaudeTheme.statusWarning)
        }
        .foregroundStyle(ClaudeTheme.textSecondary)
    }

    private func row(_ endpoint: RunEndpoint) -> some View {
        let url = endpoint.url ?? endpoint.directURL
        let inactive = task.status.isTerminal
        return HStack(spacing: 7) {
            Circle().fill(inactive ? ClaudeTheme.textTertiary : ClaudeTheme.statusSuccess)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                if inactive {
                    Text(verbatim: url.absoluteString)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .textSelection(.enabled)
                } else {
                    Link(destination: url) {
                        HStack(spacing: 4) {
                            if url.scheme == "https" {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: ClaudeTheme.size(9)))
                            }
                            Text(verbatim: url.absoluteString)
                        }
                        .foregroundStyle(ClaudeTheme.accent)
                    }
                    .multilineTextAlignment(.leading)
                    .help("Open \(url.absoluteString)")
                    .accessibilityIdentifier("run-service-open")
                }
                HStack(spacing: 4) {
                    Text(inactive ? "Inactive" : endpoint.url == nil ? "Temporary direct address" : "Running on port \(endpoint.listener.port.formatted(.number.grouping(.never)))")
                    if !inactive, endpoint.url != nil {
                        Text("·")
                        Link(destination: endpoint.directURL) {
                            Text("Open direct").underline()
                        }
                            .help("Use \(endpoint.directURL.absoluteString) if your browser can’t resolve .localhost")
                    }
                }
                .font(.caption)
                .foregroundStyle(ClaudeTheme.textSecondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .help(url.absoluteString)
            Spacer(minLength: 0)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
                copied = url
            } label: {
                Image(systemName: "doc.on.doc").frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .help("Copy service URL")
            .accessibilityLabel("Copy service URL")
            .accessibilityIdentifier("run-service-copy")
            if inactive, endpoint.id == task.endpoints.first?.id {
                Button("Rerun", action: rerun).controlSize(.small)
            }
        }
    }
}
