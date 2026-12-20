import Foundation

extension ChatMessage {
    /// Only sent photos reserve space in the transcript or warm the thumbnail cache.
    public var attachedChatImagePaths: [String] {
        var paths = attachmentPaths.filter(\.isImage).map(\.path)
        if content.contains("[Attached image:") {
            paths += ChatSession.extractDisplayedContent(from: content).imagePaths
        }
        var seen = Set<String>()
        return paths.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Local destinations in Markdown, excluding examples inside code.
    public var linkedChatImagePaths: [String] {
        guard !isStreaming, content.contains("]("),
              let document = try? AttributedString(markdown: content) else { return [] }
        var seen = Set<String>()
        return document.runs.compactMap { run in
            guard let url = run.imageURL ?? run.link, url.isFileURL || url.scheme == nil,
                  url.host?.isEmpty != false,
                  AttachmentFactory.imageExtensions.contains(url.pathExtension.lowercased()),
                  seen.insert(url.path).inserted else { return nil }
            return url.path
        }
    }

    /// Includes links for older phones that still request inline previews.
    public var localChatImagePaths: [String] {
        let attached = attachedChatImagePaths
        guard role == .assistant else { return attached }
        return attached + linkedChatImagePaths.filter { !attached.contains($0) }
    }
}
