import AppKit
import RxCodeCore
import RxCodeChatKit
import SwiftUI
import WebKit

/// Plays a local video opened from a chat link — for example one the RxCode
/// Agent generated with a video model.
struct GeneratedVideoSheet: View {
    let file: PreviewFile
    @State private var capture = PreviewCapture()
    @Environment(\.dismiss) private var dismiss

    static func canPlay(path: String) -> Bool {
        FilePreviewFormat.isVideo(path)
    }

    private var url: URL { URL(filePath: file.path) }
    private var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    var body: some View {
        NavigationStack {
            Group {
                if exists {
                    LocalVideoPreview(url: url, capture: capture)
                        .visualPreviewComments(for: url, capture: capture)
                } else {
                    ContentUnavailableView(
                        "Video Not Found", systemImage: "film",
                        description: Text("\(file.name) was moved or deleted.")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(file.name)
            .toolbar {
                ToolbarItem(placement: .automatic) {
                    PreviewCommentControls(url: url, capture: capture)
                        .disabled(!exists)
                }
                ToolbarItem(placement: .automatic) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    .help("Show in Finder")
                    .disabled(!exists)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 720, idealWidth: 860, maxWidth: .infinity, minHeight: 480, idealHeight: 560, maxHeight: .infinity)
    }
}

struct LocalVideoPreview: View {
    let url: URL
    let capture: PreviewCapture

    var body: some View {
        if url.pathExtension.lowercased() == "webm" {
            // Generated clips use WebM, which AVFoundation may not decode.
            VideoWebView(url: url, capture: capture)
        } else {
            VideoFilePreview(url: url) { capture.view = $0 }
        }
    }
}

private struct VideoWebView: NSViewRepresentable {
    let url: URL
    let capture: PreviewCapture

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        capture.view = view
        view.setValue(false, forKey: "drawsBackground")
        load(url, in: view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if view.url != url { load(url, in: view) }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {
        view.pauseAllMediaPlayback()
        view.stopLoading()
    }

    /// Opening the file itself gives WebKit's media document: native controls,
    /// scaled to fit, with sound.
    private func load(_ url: URL, in view: WKWebView) {
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }
}

private struct GeneratedVideoSheetModifier: ViewModifier {
    @Bindable var windowState: WindowState

    func body(content: Content) -> some View {
        content.sheet(item: $windowState.playingVideo) { file in
            GeneratedVideoSheet(file: file)
        }
    }
}

extension View {
    /// Presents `WindowState.playingVideo`. Attach once per window root.
    func generatedVideoSheet(_ windowState: WindowState) -> some View {
        modifier(GeneratedVideoSheetModifier(windowState: windowState))
    }
}
