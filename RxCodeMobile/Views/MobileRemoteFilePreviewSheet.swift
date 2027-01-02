import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileRemoteFilePreviewSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isAgentConversation) private var isAgentConversation
    let link: LocalFileLink
    @State private var lineDisplay: DiffView.LineDisplay = .wrap

    @State private var transfer: RemoteVideoDownload?
    @State private var video: URL?
    @State private var failure: String?
    @State private var progress: Double?
    @State private var attempt = 0
    private var showsVideo: Bool { FilePreviewFormat.isVideo(fileName) }

    private var showsMarkdown: Bool {
        isAgentConversation && link.line == nil && FilePreviewFormat(fileName: fileName) == .markdown
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(fileName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if !showsMarkdown && !showsVideo {
                            Button {
                                lineDisplay = (lineDisplay == .wrap) ? .scroll : .wrap
                            } label: {
                                Image(systemName: lineDisplay == .wrap ? "arrow.left.and.right" : "text.alignleft")
                            }
                            .accessibilityLabel(lineDisplay == .wrap ? "Switch to horizontal scroll" : "Switch to wrap")
                        }

                        Button("Done") { MobileHaptics.buttonTap(); dismiss() }
                    }
                }
        }
        .task(id: attempt) {
            if showsVideo {
                await loadVideo()
            } else {
                await state.requestRemoteFile(path: link.path, line: link.line)
            }
        }
        .onDisappear { video = nil; transfer = nil }
    }

    private func loadVideo() async {
        failure = nil
        progress = nil
        let peer = state.pairedDesktopPubkey
        let download = RemoteVideoDownload()
        var offset: Int64 = 0
        do {
            while !Task.isCancelled {
                let result = try await state.videoRange(path: link.path, offset: offset, peer: peer)
                guard result.path == link.path, result.ok, let chunk = result.video else {
                    failure = result.errorMessage ?? "Update Flowcy on your Mac to preview videos."
                    MobileHaptics.connectionError()
                    return
                }
                let url = try await download.append(chunk, name: fileName)
                try Task.checkCancellation()
                guard peer == state.pairedDesktopPubkey else { throw URLError(.networkConnectionLost) }
                offset += Int64(chunk.bytes.count)
                progress = Double(offset) / Double(chunk.total)
                if let url {
                    transfer = download
                    video = url
                    return
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            MobileHaptics.connectionError()
        }
    }

    @ViewBuilder
    private var content: some View {
        if showsVideo {
            if let video {
                VideoFilePreview(url: video)
            } else if let failure {
                errorView(failure)
            } else {
                ProgressView(value: progress) { Text("Loading video…") }
                    .frame(maxWidth: 280)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if state.isLoadingRemoteFile && state.remoteFileResult == nil {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let result = state.remoteFileResult, result.path == link.path {
            if result.ok, let text = result.content {
                fileView(text, truncated: result.truncated)
            } else {
                errorView(result.errorMessage ?? "Could not load this file.")
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fileView(_ text: String, truncated: Bool) -> some View {
        VStack(spacing: 0) {
            if truncated {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("File preview truncated.")
                    Spacer(minLength: 0)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }

            if showsMarkdown {
                MobileMarkdownFileContent(text: text)
            } else {
                DiffView(
                    lines: codeLines(in: text),
                    showsDiffMarkers: false,
                    display: lineDisplay,
                    language: SyntaxHighlighter.language(forFilename: link.path)
                )
            }
        }
    }

    private func errorView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn't Load File", systemImage: "doc.text.magnifyingglass")
        } description: {
            Text(message)
        } actions: {
            Button("Retry") {
                MobileHaptics.buttonTap()
                attempt += 1
            }
        }
    }

    private var fileName: String {
        URL(fileURLWithPath: link.path).lastPathComponent
    }

    private func codeLines(in text: String) -> [DiffLine] {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let content = lines.isEmpty ? [""] : lines
        return content.enumerated().map { index, line in
            DiffLine(
                text: line,
                kind: .context,
                oldLineNumber: nil,
                newLineNumber: index + 1
            )
        }
    }
}
