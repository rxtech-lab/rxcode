import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// Markdown produced on Linux must never fall through to local file handlers.
/// Make image links explicit so the renderer cannot probe a file on this device.
struct RuntimeMarkdown: View {
    let text: String
    let machineID: String
    let workspace: RuntimeWorkspace?
    var directory = ""
    static func baseURL(_ workspace: RuntimeWorkspace?, directory: String = "") -> URL? {
        var components = URLComponents()
        components.scheme = "rxcode-workspace"
        components.path = (workspace?.path ?? "") + "/" + directory
        return components.url
    }

    static func links(_ text: String) -> String {
        guard text.contains("![") || text.localizedCaseInsensitiveContains("<img") else { return text }
        var fence: String?
        return ChatImageLink.markdown(text).split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let trimmed = line.drop(while: \.isWhitespace)
            if let marker = fence {
                if trimmed.hasPrefix(marker) { fence = nil }
                return String(line)
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                return String(line)
            }
            return String(line)
                .replacingOccurrences(of: "![", with: "[")
                .replacingOccurrences(of: "(?i)<img\\b", with: "&lt;img", options: .regularExpression)
        }.joined(separator: "\n")
    }

    var body: some View {
        MarkdownContentView(text: Self.links(text), baseURL: Self.baseURL(workspace, directory: directory))
            .modifier(RuntimeFileLinks(machineID: machineID, workspace: workspace))
    }
}

struct RuntimeFileLinks: ViewModifier {
    let machineID: String
    let workspace: RuntimeWorkspace?
    @State private var file: RuntimeFileReference?
    @State private var denied = false

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) { return .systemAction }
            guard let workspace, let link = RuntimeFileReference.link(url),
                  let target = RuntimeFileReference(machineID: machineID, workspace: workspace, link: link) else {
                denied = true
                return .discarded
            }
            file = target
            return .handled
        })
        .sheet(item: $file) { target in
            if let machine = RuntimeDirectory.shared.machines.first(where: { $0.id == target.machineID }) {
                RuntimeFilePreview(reference: target, machine: machine)
            } else {
                UnavailableRuntimeFile()
            }
        }
        .alert("The file is outside this workspace.", isPresented: $denied) { Button("OK") {} }
        .sensoryFeedback(.selection, trigger: file?.id) { $1 != nil }
    }
}

extension PairedRuntimeSession {
    public func fileLink(_ url: URL) -> LocalFileLink? { RuntimeFileReference.link(url) }

    @ViewBuilder public func filePreview(in workspaceID: UUID, link: LocalFileLink) -> some View {
        if let host, let workspace = folders.first(where: { $0.id == workspaceID }),
           let reference = RuntimeFileReference(machineID: host.id, workspace: workspace, link: link) {
            RuntimeFilePreview(reference: reference, machine: host, directory: directory, request: request)
        } else {
            UnavailableRuntimeFile()
        }
    }
}

private struct UnavailableRuntimeFile: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ContentUnavailableView("File unavailable", systemImage: "doc.badge.ellipsis",
                                   description: Text("Check your runtime connection and the workspace path."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }.runtimeSize()
    }
}
