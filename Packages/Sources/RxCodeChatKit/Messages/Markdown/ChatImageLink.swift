import Foundation
import RxCodeCore
import SwiftUI

public nonisolated enum ChatImageLink: Identifiable, Equatable {
    case local(messageID: UUID, path: String)
    case web(URL)

    public var id: String {
        switch self {
        case .local(let id, let path): "\(id)/\(path)"
        case .web(let url): url.absoluteString
        }
    }

    public var filename: String {
        switch self {
        case .local(_, let path): (path as NSString).lastPathComponent
        case .web(let url): url.lastPathComponent
        }
    }

    static func destination(_ url: URL, in message: ChatMessage) -> Self? {
        if ["http", "https"].contains(url.scheme?.lowercased()) {
            guard AttachmentFactory.imageExtensions.contains(url.pathExtension.lowercased()) else { return nil }
            return .web(url)
        }
        guard url.isFileURL || url.scheme == nil, url.host?.isEmpty != false else { return nil }
        // MarkdownView turns bare destinations into file URLs on the phone.
        // Send the original spelling so the Mac can resolve relative paths.
        let paths = message.linkedChatImagePaths
        let target = url.relativePath
        guard let path = paths.first(where: { $0 == target })
            ?? paths.first(where: { $0 == target.removingPercentEncoding || URL(fileURLWithPath: $0) == url })
        else { return nil }
        return .local(messageID: message.id, path: path)
    }

    /// Keep the Markdown renderer and its link styling, including for image-only lines.
    static func markdown(_ text: String) -> String {
        guard text.contains("](") else { return text }
        var fenced = false
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fenced.toggle()
                return String(line)
            }
            guard !fenced, !line.hasPrefix("    "), !line.hasPrefix("\t"), line.contains("](") else { return String(line) }
            let result = NSMutableString(string: String(line))
            for match in destinations.matches(in: String(line), range: NSRange(location: 0, length: result.length)).reversed() {
                guard match.range(at: 1).location != NSNotFound else { continue }
                let label = result.substring(with: match.range(at: 1))
                let source = result.substring(with: match.range(at: match.range(at: 2).location == NSNotFound ? 3 : 2))
                guard let url = URL(string: source),
                      AttachmentFactory.imageExtensions.contains(url.pathExtension.lowercased()) else { continue }
                let title = label.isEmpty ? url.lastPathComponent : label
                result.replaceCharacters(in: match.range, with: "[\(title)](\(url.absoluteString))")
            }
            return result as String
        }.joined(separator: "\n")
    }

    private static let destinations = try! NSRegularExpression(
        pattern: #"`[^`]*`|!?\[([^\]]*)\]\(\s*(?:<([^>]+)>|([^\s)]+))(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)"#
    )
}

struct ChatImageLinkHandler: ViewModifier {
    @Environment(\.openURL) private var openURL
    let preview: ((ChatImageLink) -> Bool)?
    let message: ChatMessage

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if let preview, let link = ChatImageLink.destination(url, in: message), preview(link) {
                return .handled
            }
            openURL(url)
            return .handled
        })
    }
}
