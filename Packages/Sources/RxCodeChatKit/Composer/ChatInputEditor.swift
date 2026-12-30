#if os(macOS)
import AppKit
import Carbon.HIToolbox
import RxCodeCore

@MainActor
public final class ChatInputEditor {
    public init() {}

    public func updateMentionChips(names: [String]) {
        mentionChips?.horizontalInset = 0.75
        mentionChips?.mentions = MCPServerMentions(names: names, chatMentions: true)
    }

    public private(set) weak var textView: NSTextView?
    private(set) weak var mentionChips: ComposerMentionChipBackground?
    private var mentionArrowMonitor: Any?
    private var selectMention: (() -> Bool)?

    var isNavigatingMentions: Bool { selectMention != nil }

    func completeMention() -> Bool { selectMention?() ?? false }

    func startMentionNavigation(onSelect: @escaping () -> Bool, onMove: @escaping (Int) -> Bool) {
        stopMentionNavigation()
        selectMention = onSelect
        // The shared editor exposes callbacks for vertical movement. Intercept
        // horizontal arrows here only while the composer picker owns navigation.
        mentionArrowMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let step: Int
            switch Int(event.keyCode) {
            case kVK_LeftArrow: step = -1
            case kVK_RightArrow: step = 1
            default: return event
            }
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let editor = self?.textView,
                  let window = editor.window,
                  event.window === window, window.firstResponder === editor,
                  !editor.hasMarkedText(), editor.selectedRange().length == 0
            else { return event }
            return onMove(step) ? nil : event
        }
    }

    func stopMentionNavigation() {
        selectMention = nil
        guard let mentionArrowMonitor else { return }
        NSEvent.removeMonitor(mentionArrowMonitor)
        self.mentionArrowMonitor = nil
    }

    public func attach(to editor: NSTextView, serverNames: [String], projects: [ProjectMentionSelection] = []) {
        textView = editor
        guard let clip = editor.superview else { return }
        let chips = ComposerMentionChipBackground()
        chips.editor = editor
        chips.threadLayout = ThreadMentionChipLayout(editor: editor)
        chips.mentions = MCPServerMentions(names: serverNames)
        chips.projects = projects
        chips.setAccessibilityElement(false)
        chips.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(chips, positioned: .below, relativeTo: editor)
        NSLayoutConstraint.activate([
            chips.leadingAnchor.constraint(equalTo: editor.leadingAnchor),
            chips.trailingAnchor.constraint(equalTo: editor.trailingAnchor),
            chips.topAnchor.constraint(equalTo: editor.topAnchor),
            chips.bottomAnchor.constraint(equalTo: editor.bottomAnchor)
        ])
        mentionChips = chips
    }
}

/// Paints behind the editor so selection, copy, IME, and attachment chips all use the original text.
final class ComposerMentionChipBackground: NSView {
    weak var editor: NSTextView?
    var threadLayout: ThreadMentionChipLayout?
    var horizontalInset: CGFloat = 2
    var mentions = MCPServerMentions(names: []) { didSet { needsDisplay = true } }
    var projects: [ProjectMentionSelection] = [] { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func mentionRanges(in text: String) -> [NSRange] {
        let ranges = mentions.ranges(in: text)
        guard !projects.isEmpty else { return ranges }
        let projectRanges = projects.compactMap { ProjectMentionMatcher.range(of: $0, in: text) }
        // A server can share a name with a project or match the first word of its name.
        return projectRanges + ranges.filter { range in
            !projectRanges.contains { NSIntersectionRange(range, $0).length > 0 }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, let layout = editor.layoutManager, let container = editor.textContainer else { return }
        let accent = NSColor(ClaudeTheme.accent)
        accent.withAlphaComponent(0.18).setFill()
        accent.withAlphaComponent(0.45).setStroke()
        let origin = editor.textContainerOrigin
        let inset = horizontalInset
        let text = editor.string
        let threads = threadLayout?.matches(in: text) ?? []
        for range in mentionRanges(in: text) where !threads.contains(where: {
            NSIntersectionRange(range, $0.range).length > 0
        }) {
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                           in: container) { rect, _ in
                let bounds = rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -inset, dy: 0.5)
                guard bounds.intersects(dirtyRect) else { return }
                let chip = NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5)
                chip.fill()
                chip.lineWidth = 0.75
                chip.stroke()
            }
        }
        let font = editor.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: accent, .paragraphStyle: paragraph]
        for thread in threads {
            let glyph = layout.glyphIndexForCharacter(at: thread.range.location)
            let bounds = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 1, dy: 0.5)
            guard bounds.intersects(dirtyRect) else { continue }
            let chip = NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5)
            chip.fill()
            chip.lineWidth = 0.75
            chip.stroke()
            (thread.label as NSString).draw(
                with: bounds.insetBy(dx: 5, dy: 0), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes
            )
        }
    }
}
#endif
