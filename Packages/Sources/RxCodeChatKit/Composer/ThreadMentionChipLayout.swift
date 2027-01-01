#if os(macOS)
import AppKit
import RxCodeCore

struct ComposerThreadMention {
    let range: NSRange
    let title: String

    private static let pattern = try! NSRegularExpression(
        pattern: #"@\[((?:\\[\\\[\]]|[^\\\[\]\r\n])*)\]\(((?:flowcy|rxcode)://thread/open\?[^)\s]+)\)"#
    )

    static func matches(in text: String) -> [Self] {
        guard text.contains("://thread/open?") else { return [] }
        let source = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            guard let url = URL(string: source.substring(with: match.range(at: 2))),
                  ThreadDeepLink(url) != nil else { return nil }
            let title = source.substring(with: match.range(at: 1))
                .replacingOccurrences(of: #"\\([\\\[\]])"#, with: "$1", options: .regularExpression)
            return Self(range: match.range, title: title.isEmpty ? String(localized: "Thread", bundle: .module) : title)
        }
    }

    var label: String { "@" + title }

    static func displayText(for text: String) -> String {
        let display = NSMutableString(string: text)
        for mention in matches(in: text).reversed() {
            display.replaceCharacters(in: mention.range, with: mention.label)
        }
        return display as String
    }
}

/// Gives the mention a single layout box while retaining its source characters for copy and send.
final class ThreadMentionChipLayout: NSObject, NSLayoutManagerDelegate, NSTextViewDelegate {
    private weak var glyphDelegate: (any NSLayoutManagerDelegate)?
    private weak var textDelegate: (any NSTextViewDelegate)?
    private var cachedText: String?
    private var mentions: [ComposerThreadMention] = []
    private var expandingEdit = false

    init(editor: NSTextView) {
        glyphDelegate = editor.layoutManager?.delegate
        textDelegate = editor.delegate
        super.init()
        editor.layoutManager?.delegate = self
        editor.delegate = self
    }

    func matches(in text: String) -> [ComposerThreadMention] {
        if cachedText != text {
            cachedText = text
            mentions = ComposerThreadMention.matches(in: text)
        }
        return mentions
    }

    func layoutManager(
        _ manager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes: UnsafePointer<Int>,
        font: NSFont, forGlyphRange range: NSRange
    ) -> Int {
        let mentions = manager.textStorage.map { matches(in: $0.string) } ?? []
        let indexes = UnsafeBufferPointer(start: characterIndexes, count: range.length)
        var updated = Array(UnsafeBufferPointer(start: properties, count: range.length))
        var changed = false
        for index in updated.indices {
            let character = indexes[index]
            guard let mention = mentions.first(where: { NSLocationInRange(character, $0.range) }) else { continue }
            changed = true
            updated[index] = character == mention.range.location ? .controlCharacter : .null
        }
        return updated.withUnsafeBufferPointer { buffer in
            guard let updatedProperties = buffer.baseAddress else { return 0 }
            let originalCount = glyphDelegate?.layoutManager?(
                manager, shouldGenerateGlyphs: glyphs, properties: updatedProperties,
                characterIndexes: characterIndexes, font: font, forGlyphRange: range
            ) ?? 0
            guard originalCount == 0, changed else { return originalCount }
            manager.setGlyphs(glyphs, properties: updatedProperties, characterIndexes: characterIndexes,
                              font: font, forGlyphRange: range)
            return range.length
        }
    }

    func layoutManager(
        _ manager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
        forControlCharacterAt index: Int
    ) -> NSLayoutManager.ControlCharacterAction {
        if mention(startingAt: index, in: manager) != nil { return .whitespace }
        return glyphDelegate?.layoutManager?(manager, shouldUse: action, forControlCharacterAt: index) ?? action
    }

    func layoutManager(
        _ manager: NSLayoutManager, boundingBoxForControlGlyphAt glyph: Int, for container: NSTextContainer,
        proposedLineFragment fragment: NSRect, glyphPosition: NSPoint, characterIndex: Int
    ) -> NSRect {
        guard let mention = mention(startingAt: characterIndex, in: manager) else {
            return glyphDelegate?.layoutManager?(
                manager, boundingBoxForControlGlyphAt: glyph, for: container, proposedLineFragment: fragment,
                glyphPosition: glyphPosition, characterIndex: characterIndex
            ) ?? .zero
        }
        let font = container.textView?.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let width = ceil((mention.label as NSString).size(withAttributes: [.font: font]).width) + 12
        return NSRect(x: 0, y: 0, width: min(width, max(1, fragment.width)), height: ceil(font.ascender - font.descender))
    }

    private func mention(startingAt index: Int, in manager: NSLayoutManager) -> ComposerThreadMention? {
        guard let text = manager.textStorage?.string else { return nil }
        return matches(in: text).first { $0.range.location == index }
    }

    func textDidChange(_ notification: Notification) {
        textDelegate?.textDidChange?(notification)
    }

    func textDidBeginEditing(_ notification: Notification) {
        textDelegate?.textDidBeginEditing?(notification)
    }

    func textDidEndEditing(_ notification: Notification) {
        textDelegate?.textDidEndEditing?(notification)
    }

    func textView(_ editor: NSTextView, willChangeSelectionFromCharacterRange old: NSRange,
                  toCharacterRange proposed: NSRange) -> NSRange {
        guard !editor.hasMarkedText() else { return proposed }
        let mentions = matches(in: editor.string)
        if proposed.length == 0, let mention = mentions.first(where: {
            $0.range.location < proposed.location && NSLocationInRange(proposed.location, $0.range)
        }) {
            let end = NSMaxRange(mention.range)
            let movesLeft = old.location >= end
            return NSRange(location: movesLeft ? mention.range.location : end, length: 0)
        }
        return enclosingMentions(in: proposed, mentions: mentions)
    }

    func textView(_ editor: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard !expandingEdit, !editor.hasMarkedText(), range.length > 0, let replacementString else { return true }
        let expanded = enclosingMentions(in: range, mentions: matches(in: editor.string))
        guard expanded != range else { return true }
        // Delete the entire mention when Backspace or Forward Delete touches its source.
        expandingEdit = true
        defer { expandingEdit = false }
        editor.insertText(replacementString, replacementRange: expanded)
        return false
    }

    private func enclosingMentions(in range: NSRange, mentions: [ComposerThreadMention]) -> NSRange {
        mentions.reduce(range) { selection, mention in
            NSIntersectionRange(selection, mention.range).length > 0 ? NSUnionRange(selection, mention.range) : selection
        }
    }
}
#endif
