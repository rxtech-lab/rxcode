import QuickLook
import RxCodeChatKit
import RxCodeCore
import SwiftUI

nonisolated struct MobileAgentFilePreview {
    struct MarkdownFile: Identifiable {
        let url: URL
        let name: String
        let text: String
        var id: URL { url }
    }

    struct Video: Identifiable {
        let url: URL
        let name: String
        var id: URL { url }
    }

    var video: Video?
    var markdown: MarkdownFile?
    var quickLook: URL?

    @concurrent static func open(_ url: URL, filename: String, contentType: String? = nil) async throws -> Self {
        // The cache may shorten a long filename, including its extension.
        let mime = contentType?.split(separator: ";", maxSplits: 1).first?.lowercased()
        if FilePreviewFormat.isVideo(filename, contentType: mime) {
            return Self(video: Video(url: url, name: filename))
        }
        guard FilePreviewFormat(fileName: filename) == .markdown || mime == "text/markdown" else {
            return Self(quickLook: url)
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let text = FilePreviewFormat.decodeSource(data) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return Self(markdown: MarkdownFile(url: url, name: filename, text: text))
    }
}

extension View {
    func mobileAgentFilePreview(_ preview: Binding<MobileAgentFilePreview>) -> some View {
        quickLookPreview(preview.quickLook)
            .sheet(item: preview.video) { file in
                NavigationStack {
                    VideoFilePreview(url: file.url)
                        .navigationTitle(file.name)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") {
                                    MobileHaptics.buttonTap()
                                    preview.video.wrappedValue = nil
                                }
                            }
                            ToolbarItem { ShareLink(item: file.url) }
                        }
                }
                .mobileSheetPresentation([.large])
            }
            .sheet(item: preview.markdown) { file in
                NavigationStack {
                    MobileMarkdownFileContent(text: file.text)
                        .navigationTitle(file.name)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") {
                                    MobileHaptics.buttonTap()
                                    preview.markdown.wrappedValue = nil
                                }
                            }
                            ToolbarItem { ShareLink(item: file.url) }
                        }
                }
                .mobileSheetPresentation([.large])
            }
    }
}

struct MobileMarkdownFileContent: View {
    let text: String

    var body: some View {
        if text.isEmpty {
            ContentUnavailableView("Empty File", systemImage: "doc.text")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                MarkdownContentView(text: text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .accessibilityIdentifier("agent-markdown-preview")
        }
    }
}
