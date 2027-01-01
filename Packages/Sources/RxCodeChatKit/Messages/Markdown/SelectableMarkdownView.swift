#if os(macOS)
import AgentMarkdownUI
import AppKit
import RxCodeCore
import SwiftUI

/// AppKit uses one text storage for the entire document, so a selection can
/// extend across headings, paragraphs, list items, and other Markdown blocks.
struct SelectableMarkdownView: NSViewRepresentable {
    @Environment(\.openURL) private var openURL

    let text: String
    let baseURL: URL?
    let style: MarkdownStyle
    let expandsHorizontally: Bool
    let imagePreviewHeight: CGFloat?
    let onOpenLink: MarkdownView.LinkHandler?
    let markedRanges: [NSRange]
    let strikeProgress: CGFloat?
    let openAnnotation: ((Int, CGRect) -> Void)?
    var onSelect: ((MarkdownTextSelection?) -> Void)?
    var selectionMenuItems: [MarkdownSelectionMenuItem] = []

    func makeNSView(context: Context) -> MarkdownTextView {
        MarkdownTextView(usingTextLayoutManager: false)
    }

    func updateNSView(_ view: MarkdownTextView, context: Context) {
        view.openLink = { url in
            if let onOpenLink {
                OpenURLAction(handler: onOpenLink)(url)
            } else {
                openURL(url)
            }
        }
        view.openAnnotation = openAnnotation
        view.onSelect = onSelect
        view.selectionMenuItems = selectionMenuItems
        view.display(text: text, baseURL: baseURL, style: style, imagePreviewHeight: imagePreviewHeight,
                     markedRanges: markedRanges, striking: strikeProgress != nil,
                     tracksSource: onSelect != nil)
        if let strikeProgress { view.setStrikeProgress(strikeProgress) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownTextView, context: Context) -> CGSize? {
        nsView.measure(width: proposal.width, expandsHorizontally: expandsHorizontally)
    }

    static func dismantleNSView(_ view: MarkdownTextView, coordinator: ()) {
        view.cancelImageLoads()
    }
}

/// A context menu item offered for selected text in a selectable Markdown view.
public struct MarkdownSelectionMenuItem {
    public let title: String
    public let systemImage: String?
    public let identifier: String
    /// Receives the selected text as displayed.
    public let action: @MainActor (String) -> Void

    public init(title: String, systemImage: String? = nil, identifier: String,
                action: @escaping @MainActor (String) -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.identifier = identifier
        self.action = action
    }
}

/// A settled text selection in a selectable Markdown view.
public struct MarkdownTextSelection {
    /// The selected text as displayed.
    public let text: String
    /// The UTF-16 range of the selection in the source Markdown, when known.
    public let sourceRange: NSRange?
    /// The selection's bounds in the Markdown view's coordinate space.
    public let bounds: CGRect
    /// Collapses the selection in the text view.
    public let clear: @MainActor () -> Void
}

final class MarkdownTextView: NSTextView, NSTextViewDelegate {
    private struct Input: Equatable {
        var text: String
        var baseURL: URL?
        var colors: [Color]
        var metrics: [CGFloat]
        var imagePreviewHeight: CGFloat?
        var markedRanges: [NSRange]
        var striking: Bool
        var tracksSource: Bool
    }

    private var input: Input?
    // SwiftUI alternates between ideal and constrained proposals. Keep the
    // used extents so probing either width again doesn't reflow the document.
    private var measuredExtents: [CGFloat: CGSize] = [:]
    private var codeButtons: [(header: Int, code: String, button: NSButton)] = []
    private var imageTasks: [Task<Void, Never>] = []
    var openLink: ((URL) -> Void)?
    var openAnnotation: ((Int, CGRect) -> Void)?
    /// Receives the settled selection: after the mouse is released, after
    /// keyboard selection changes, and `nil` when the selection collapses.
    var onSelect: ((MarkdownTextSelection?) -> Void)?
    var selectionMenuItems: [MarkdownSelectionMenuItem] = []
    private var sourceMap: MarkdownSourceMap?
    private var isTrackingMouse = false
    private var isApplyingInput = false
    private var reportedSelection: NSRange?
    private var strikeRanges: [NSRange] = []
    private var strikeProgress: CGFloat = 0

    func cancelImageLoads() {
        for task in imageTasks { task.cancel() }
        imageTasks.removeAll()
    }

    func display(text: String, baseURL: URL?, style: MarkdownStyle, imagePreviewHeight: CGFloat? = nil,
                 markedRanges: [NSRange] = [], striking: Bool = false, tracksSource: Bool = false) {
        let next = Input(text: text, baseURL: baseURL,
                         colors: [style.bodyColor, style.secondaryColor, style.accentColor, style.codeTextColor,
                                  style.codeBackground, style.codeHeaderBackground, style.borderColor, style.tableHeaderBackground],
                         metrics: [style.bodyFontSize, style.lineSpacing, style.blockSpacing],
                         imagePreviewHeight: imagePreviewHeight,
                         markedRanges: markedRanges, striking: striking, tracksSource: tracksSource)
        guard input != next else { return }
        let previousSelection = input?.text == text ? selectedRange() : nil
        input = next

        isEditable = false
        isSelectable = true
        isRichText = true
        isVerticallyResizable = false
        isHorizontallyResizable = false
        drawsBackground = false
        delegate = self
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        textContainer?.heightTracksTextView = false
        // Links and change annotations style themselves; AppKit's default link
        // attributes would recolor every annotated passage in the accent color.
        linkTextAttributes = [.cursor: NSCursor.pointingHand]

        let document = MarkdownTextDocument(text: text, baseURL: baseURL, style: style, markedRanges: markedRanges,
                                            striking: striking, tracksSource: tracksSource,
                                            compactImagePlaceholder: imagePreviewHeight != nil)
        setStrikeProgress(0)
        strikeRanges = document.strikeRanges
        sourceMap = document.sourceMap
        isApplyingInput = true
        measuredExtents.removeAll(keepingCapacity: true)
        textStorage?.setAttributedString(document.content)
        if let previousSelection, NSMaxRange(previousSelection) <= document.content.length {
            setSelectedRange(previousSelection)
        }
        isApplyingInput = false
        reportSelection()

        for item in codeButtons { item.button.removeFromSuperview() }
        codeButtons = document.codeBlocks.enumerated().map { index, block in
            let button = NSButton(title: String(localized: "Copy", bundle: .module), target: self, action: #selector(copyCode(_:)))
            button.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            button.font = .systemFont(ofSize: style.bodyFontSize * 0.73)
            button.imagePosition = .imageLeading
            button.isBordered = false
            button.tag = index
            button.sizeToFit()
            addSubview(button)
            return (block.header, block.code, button)
        }

        cancelImageLoads()
        imageTasks = document.images.map { image in
            Task { [weak self] in
                guard let data = try? await Self.loadImage(at: image.url), !Task.isCancelled,
                      let nativeImage = NSImage(data: data), nativeImage.isValid, let self else { return }
                let attachment = NSTextAttachment()
                attachment.attachmentCell = MarkdownImageCell(image: nativeImage, previewHeight: imagePreviewHeight,
                                                               sourceURL: imagePreviewHeight == nil ? nil : image.url)
                measuredExtents.removeAll(keepingCapacity: true)
                textStorage?.addAttribute(.attachment, value: attachment, range: image.range)
                invalidateIntrinsicContentSize()
                needsLayout = true
                needsDisplay = true
            }
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    @concurrent private static func loadImage(at url: URL) async throws -> Data {
        if url.isFileURL {
            return try Data(contentsOf: url)
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        return try await URLSession.shared.data(for: request).0
    }

    func measure(width proposedWidth: CGFloat?, expandsHorizontally: Bool) -> CGSize {
        guard let textContainer, let layoutManager else { return .zero }
        if let proposedWidth, proposedWidth <= 0 { return .zero }
        let width = proposedWidth.flatMap { $0.isFinite ? $0 : nil } ?? 640
        let extent: CGSize
        if let cached = measuredExtents[width] {
            extent = cached
        } else {
            let size = NSSize(width: max(1, width), height: .greatestFiniteMagnitude)
            if textContainer.containerSize != size { textContainer.containerSize = size }
            layoutManager.ensureLayout(for: textContainer)
            let used = layoutManager.usedRect(for: textContainer)
            extent = CGSize(width: ceil(used.maxX), height: ceil(used.maxY))
            if measuredExtents.count >= 6 { measuredExtents.removeAll(keepingCapacity: true) }
            measuredExtents[width] = extent
            // The final proposal may hit the cache without another frame change.
            if bounds.width != size.width { needsLayout = true }
        }
        let measuredWidth = expandsHorizontally && proposedWidth?.isFinite == true ? width : min(width, extent.width)
        return CGSize(width: measuredWidth, height: extent.height)
    }

    override func layout() {
        super.layout()
        guard let textContainer, let layoutManager else { return }
        let size = NSSize(width: max(1, bounds.width), height: .greatestFiniteMagnitude)
        if textContainer.containerSize != size { textContainer.containerSize = size }
        for item in codeButtons {
            let glyph = layoutManager.glyphIndexForCharacter(at: item.header)
            let headerRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            var frame = item.button.frame
            frame.origin = NSPoint(x: max(headerRect.minX, headerRect.maxX - frame.width), y: headerRect.midY - frame.height / 2)
            item.button.frame = frame
        }
    }

    override func mouseDown(with event: NSEvent) {
        // NSTextView tracks the drag inside mouseDown, so the selection has
        // settled when it returns.
        isTrackingMouse = true
        super.mouseDown(with: event)
        isTrackingMouse = false
        reportSelection()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        let range = selectedRange()
        guard !selectionMenuItems.isEmpty, range.length > 0, let selected = selection(for: range)?.text else { return menu }
        let result = menu ?? NSMenu()
        for (index, item) in selectionMenuItems.enumerated() {
            let menuItem = NSMenuItem(title: item.title, action: #selector(performSelectionMenuItem(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = SelectionMenuPayload(index: index, text: selected)
            menuItem.identifier = NSUserInterfaceItemIdentifier(item.identifier)
            menuItem.setAccessibilityIdentifier(item.identifier)
            if let symbol = item.systemImage {
                menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            }
            result.insertItem(menuItem, at: index)
        }
        result.insertItem(.separator(), at: selectionMenuItems.count)
        return result
    }

    @objc private func performSelectionMenuItem(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? SelectionMenuPayload,
              selectionMenuItems.indices.contains(payload.index) else { return }
        selectionMenuItems[payload.index].action(payload.text)
        let range = selectedRange()
        setSelectedRange(NSRange(location: NSMaxRange(range), length: 0))
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isTrackingMouse, !isApplyingInput else { return }
        reportSelection()
    }

    private func reportSelection() {
        guard let onSelect else { return }
        let range = selectedRange()
        let current = range.length > 0 ? range : nil
        guard current != reportedSelection else { return }
        reportedSelection = current
        // Selection can change while SwiftUI updates this view; report afterwards.
        Task { @MainActor [weak self] in
            guard let self, self.reportedSelection == current else { return }
            onSelect(current.flatMap { self.selection(for: $0) })
        }
    }

    func selection(for range: NSRange) -> MarkdownTextSelection? {
        guard let layoutManager, let textContainer, let storage = textStorage, NSMaxRange(range) <= storage.length else { return nil }
        let text = storage.attributedSubstring(from: range).string
            .replacingOccurrences(of: "⌫", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let bounds = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        return MarkdownTextSelection(text: text, sourceRange: sourceMap?.sourceRange(forRendered: range), bounds: bounds) { [weak self] in
            guard let self, self.selectedRange() == range else { return }
            self.setSelectedRange(NSRange(location: NSMaxRange(range), length: 0))
        }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let openAnnotation, let storage = textStorage, (0..<storage.length).contains(charIndex),
           let index = storage.attribute(.markdownAnnotation, at: charIndex, effectiveRange: nil) as? Int,
           let layoutManager, let textContainer {
            let glyph = layoutManager.glyphIndexForCharacter(at: charIndex)
            let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
            openAnnotation(index, rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y))
            return true
        }
        guard let url = link as? URL, let openLink else { return false }
        openLink(url)
        return true
    }

    func textView(_ textView: NSTextView, urlForContentsOf textAttachment: NSTextAttachment, at charIndex: Int) -> URL? {
        (textAttachment.attachmentCell as? MarkdownImageCell)?.sourceURL
    }

    func setStrikeProgress(_ progress: CGFloat) {
        guard progress != strikeProgress, let layoutManager else { return }
        for range in strikeRanges {
            let before = Int(ceil(CGFloat(range.length) * strikeProgress))
            let after = Int(ceil(CGFloat(range.length) * progress))
            let changed = NSRange(location: range.location + min(before, after), length: abs(before - after))
            guard changed.length > 0 else { continue }
            if after > before {
                layoutManager.addTemporaryAttributes([
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: NSColor.secondaryLabelColor
                ], forCharacterRange: changed)
            } else {
                layoutManager.removeTemporaryAttribute(.strikethroughStyle, forCharacterRange: changed)
                layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: changed)
            }
        }
        strikeProgress = progress
    }

    @objc private func copyCode(_ sender: NSButton) {
        guard codeButtons.indices.contains(sender.tag) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(codeButtons[sender.tag].code, forType: .string)
        sender.title = String(localized: "Copied", bundle: .module)
        sender.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        sender.sizeToFit()
        needsLayout = true
        Task { [weak self, weak sender] in
            try? await Task.sleep(for: .seconds(2))
            guard let sender else { return }
            sender.title = String(localized: "Copy", bundle: .module)
            sender.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            sender.sizeToFit()
            self?.needsLayout = true
        }
    }
}

private final class SelectionMenuPayload: NSObject {
    let index: Int
    let text: String

    init(index: Int, text: String) {
        self.index = index
        self.text = text
    }
}

private final class MarkdownImageCell: NSTextAttachmentCell {
    private let imageSize: NSSize
    private let previewHeight: CGFloat?
    let sourceURL: URL?

    init(image: NSImage, previewHeight: CGFloat?, sourceURL: URL?) {
        imageSize = image.size
        self.previewHeight = previewHeight
        self.sourceURL = sourceURL
        super.init(imageCell: image)
    }

    required init(coder: NSCoder) {
        imageSize = .zero
        previewHeight = nil
        sourceURL = nil
        super.init(coder: coder)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        // TextKit sizes the glyph with cellFrame, but the default cell draws the image at its original size.
        image?.draw(in: cellFrame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override nonisolated func cellFrame(
        for textContainer: NSTextContainer,
        proposedLineFragment lineFrag: NSRect,
        glyphPosition position: NSPoint,
        characterIndex charIndex: Int
    ) -> NSRect {
        guard imageSize.width > 0, imageSize.height > 0 else {
            return super.cellFrame(for: textContainer, proposedLineFragment: lineFrag,
                                   glyphPosition: position, characterIndex: charIndex)
        }
        let widthScale = max(1, lineFrag.width - position.x) / imageSize.width
        let heightScale = previewHeight.map { $0 / imageSize.height } ?? 1
        let scale = min(1, widthScale, heightScale)
        return NSRect(x: 0, y: 0, width: imageSize.width * scale, height: imageSize.height * scale)
    }
}
#endif
