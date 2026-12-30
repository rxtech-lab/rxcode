#if os(macOS)
import AgentMarkdownUI
import AppKit
import RxCodeCore
import SwiftUI

final class MarkdownTextDocument {
    struct ImageRequest {
        var url: URL
        var range: NSRange
    }

    let content = NSMutableAttributedString()
    private(set) var codeBlocks: [(header: Int, code: String)] = []
    private(set) var images: [ImageRequest] = []
    private(set) var strikeRanges: [NSRange] = []
    private(set) var sourceMap: MarkdownSourceMap?
    private let style: MarkdownStyle
    private let baseURL: URL?
    private let highlightCode: Bool
    private let compactImagePlaceholder: Bool
    private var tables: [Int: NSTextTable] = [:]
    private var quoteBlocks: [Int: NSTextTableBlock] = [:]

    init(text: String, baseURL: URL?, style: MarkdownStyle, markedRanges: [NSRange], striking: Bool,
         tracksSource: Bool = false, highlightCode: Bool = true, compactImagePlaceholder: Bool = false) {
        self.highlightCode = highlightCode
        self.compactImagePlaceholder = compactImagePlaceholder
        self.style = style
        self.baseURL = baseURL
        if !markedRanges.isEmpty || tracksSource { sourceMap = MarkdownSourceMap(markdown: text) }
        let parsed = (try? AttributedString(markdown: text, options: .init(
            failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: sourceMap != nil)))
            ?? AttributedString(text)
        var previous: [PresentationIntent.IntentType] = []
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let components = intent?.components ?? []
            appendBlock(parsed[range], components: components, previous: previous)
            previous = components
        }
        if content.length > 0 {
            content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1))
        }
        if let sourceMap { mark(markedRanges, in: sourceMap, striking: striking) }
    }

    private func mark(_ ranges: [NSRange], in map: MarkdownSourceMap, striking: Bool) {
        var markers: [(offset: Int, index: Int)] = []
        for (index, source) in ranges.enumerated() {
            let visible = map.renderedRanges(for: source)
            if striking {
                strikeRanges.append(contentsOf: visible)
            } else if visible.isEmpty {
                markers.append((min(content.length, map.insertionPoint(for: source.location)), index))
            } else {
                for range in visible { content.addAttributes(annotationAttributes(index), range: range) }
            }
        }
        // Insert from the end so the source map still addresses the original layout.
        for (offset, index) in markers.sorted(by: { ($0.offset, $0.index) > ($1.offset, $1.index) }) {
            var attributes = annotationAttributes(index)
            attributes[.font] = NSFont.systemFont(ofSize: style.bodyFontSize)
            attributes[.foregroundColor] = NSColor(style.accentColor)
            attributes[.underlineStyle] = nil
            attributes[.toolTip] = String(localized: "Show change details", bundle: .module)
            if content.length > 0 {
                attributes[.paragraphStyle] = content.attribute(.paragraphStyle, at: min(offset, content.length - 1), effectiveRange: nil)
            }
            let marker = NSAttributedString(string: "⌫", attributes: attributes)
            content.insert(marker, at: offset)
            sourceMap?.shiftRendered(from: offset, by: marker.length)
            for i in codeBlocks.indices where codeBlocks[i].header >= offset { codeBlocks[i].header += marker.length }
            for i in images.indices where images[i].range.location >= offset { images[i].range.location += marker.length }
        }
    }

    /// Changed passages keep their regular text color and get a quiet dotted
    /// underline, so a heavily revised document still reads like a document.
    private func annotationAttributes(_ index: Int) -> [NSAttributedString.Key: Any] {
        [.markdownAnnotation: index, .link: URL(string: "rxcode-annotation:\(index)")!,
         .underlineStyle: NSUnderlineStyle.single.union(.patternDot).rawValue,
         .underlineColor: NSColor(style.accentColor).withAlphaComponent(0.6)]
    }

    private func appendBlock(
        _ block: AttributedSubstring,
        components: [PresentationIntent.IntentType],
        previous: [PresentationIntent.IntentType]
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.paragraphSpacingBefore = content.length == 0 ? 0 : style.blockSpacing
        var size = style.bodyFontSize
        var weight: NSFont.Weight = .regular
        var color = style.bodyColor
        switch components.first?.kind {
        case .header(let level):
            size = style.headingFontSize(level: level)
            weight = level <= 2 ? .bold : .semibold
        case .codeBlock(let language):
            appendCode(String(block.characters), language: language, paragraph: paragraph, position: block.runs.first?.markdownSourcePosition)
            return
        case .tableCell(let column):
            let cell = tableCell(column: column, components: components)
            paragraph.textBlocks = cell.map { [$0] } ?? []
            paragraph.paragraphSpacingBefore = 0
            size *= 0.92
            if components.contains(where: { $0.kind == .tableHeaderRow }) {
                weight = .semibold
            } else {
                color = style.secondaryColor
            }
        case .thematicBreak:
            let rule = blockCell(table: NSTextTable(), row: 0, column: 0, background: style.borderColor, padding: 0)
            paragraph.textBlocks = [rule]
            append(" \n", font: .systemFont(ofSize: 1), color: color, paragraph: paragraph)
            return
        default:
            break
        }

        let quote = components.first(where: { $0.kind == .blockQuote })
        if let quote {
            color = style.secondaryColor
            if paragraph.textBlocks.isEmpty {
                paragraph.textBlocks = [quoteBlock(identity: quote.identity)]
                paragraph.paragraphSpacingBefore = 0
            }
        }

        if let itemIndex = components.firstIndex(where: {
            if case .listItem = $0.kind { return true }
            return false
        }), case .listItem(let number) = components[itemIndex].kind {
            let list = components.dropFirst(itemIndex + 1).first
            let ordered = list?.kind == .orderedList
            let marker = ordered ? "\(number)." : "-"
            let nesting = components.filter { $0.kind == .orderedList || $0.kind == .unorderedList }.count - 1
            paragraph.firstLineHeadIndent += CGFloat(max(0, nesting)) * 18
            let markerFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            let markerWidth = (marker as NSString).size(withAttributes: [.font: markerFont]).width
            paragraph.headIndent = paragraph.firstLineHeadIndent + max(12, ceil(markerWidth)) + 8
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: paragraph.headIndent)]
            if let list, previous.contains(where: { $0.identity == list.identity }) {
                paragraph.paragraphSpacingBefore = 5
            }
            if !previous.contains(where: { $0.identity == components[itemIndex].identity }) {
                append(marker + "\t", font: markerFont, color: style.accentColor, paragraph: paragraph)
            } else {
                paragraph.firstLineHeadIndent = paragraph.headIndent
            }
        }

        for run in block.runs {
            let start = content.length
            defer { sourceMap?.record(run.markdownSourcePosition, in: content, from: start) }
            let value = String(block[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            if let imageURL = run.imageURL, block.runs.count == 1 {
                appendImage(url: imageURL, alt: value, paragraph: paragraph)
                continue
            }
            if intent.contains(.inlineHTML) || intent.contains(.blockHTML),
               let image = Self.htmlImage(value) {
                appendImage(url: image.url, alt: image.alt, paragraph: paragraph)
                continue
            }
            let isCode = intent.contains(.code)
            let runWeight: NSFont.Weight = intent.contains(.stronglyEmphasized) ? .semibold : weight
            var font = isCode ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size, weight: runWeight)
            if intent.contains(.emphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            let link = run.link.map(resolve)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(link != nil ? style.accentColor : isCode ? style.codeTextColor : color),
                .paragraphStyle: paragraph
            ]
            attributes[.link] = link
            if link != nil { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if isCode { attributes[.backgroundColor] = NSColor(style.codeBackground) }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            let visible = quote != nil && intent.contains(.softBreak) ? "\n" : value
            content.append(NSAttributedString(string: visible, attributes: attributes))
        }
        append("\n", font: .systemFont(ofSize: size, weight: weight), color: color, paragraph: paragraph)
    }

    private func appendCode(_ source: String, language: String?, paragraph: NSMutableParagraphStyle, position: AttributedString.MarkdownSourcePosition?) {
        if language?.lowercased() == "mermaid", let diagram = MermaidFlowchart(source) {
            appendFlowchart(diagram, paragraph: paragraph, position: position)
            return
        }
        let code = source.hasSuffix("\n") ? String(source.dropLast()) : source
        let table = NSTextTable()
        table.numberOfColumns = 1
        let header = paragraph.mutableCopy() as! NSMutableParagraphStyle
        header.textBlocks = [blockCell(table: table, row: 0, column: 0, background: style.codeHeaderBackground, padding: 6)]
        codeBlocks.append((content.length, code))
        let label = (language?.isEmpty == false ? language : nil) ?? " "
        append(label + "\n", font: .monospacedSystemFont(ofSize: style.bodyFontSize * 0.73, weight: .medium),
               color: style.secondaryColor, paragraph: header)
        paragraph.paragraphSpacingBefore = 0
        paragraph.textBlocks = [blockCell(table: table, row: 1, column: 0, background: style.codeBackground, padding: 12)]
        let size = style.bodyFontSize * 0.88
        let start = content.length
        if highlightCode, let language, !language.isEmpty, !code.isEmpty {
            let highlighted = NSMutableAttributedString(attributedString: SyntaxHighlighter.highlightNS(
                code, language: language, fontSize: size, colors: ThemeStore.shared.colors
            ))
            highlighted.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: highlighted.length))
            content.append(highlighted)
        } else {
            append(code, font: .monospacedSystemFont(ofSize: size, weight: .regular), color: style.codeTextColor, paragraph: paragraph)
        }
        sourceMap?.record(position, in: content, from: start, codeBlock: true)
        append("\n", font: .monospacedSystemFont(ofSize: size, weight: .regular), color: style.codeTextColor, paragraph: paragraph)
    }

    private func appendFlowchart(_ diagram: MermaidFlowchart, paragraph: NSMutableParagraphStyle,
                                 position: AttributedString.MarkdownSourcePosition?) {
        let table = NSTextTable()
        table.numberOfColumns = 1
        table.setValue(100, type: .percentageValueType, for: .width)
        paragraph.alignment = .center
        let font = NSFont.systemFont(ofSize: style.bodyFontSize, weight: .medium)
        for (index, node) in diagram.steps.enumerated() {
            if index > 0 {
                paragraph.textBlocks = [blockCell(table: table, row: index * 2 - 1, column: 0,
                                                  background: .clear, padding: 2)]
                append("↓\n", font: font, color: style.accentColor, paragraph: paragraph)
            }
            let box = blockCell(table: table, row: index * 2, column: 0, background: style.codeBackground, padding: 8)
            box.setWidth(1, type: .absoluteValueType, for: .border)
            box.setBorderColor(NSColor(style.borderColor))
            paragraph.textBlocks = [box]
            let start = content.length
            append(node.label + "\n", font: font, color: style.bodyColor, paragraph: paragraph)
            sourceMap?.recordDiagramLabel(node, in: position, at: start)
        }
    }

    private func tableCell(column: Int, components: [PresentationIntent.IntentType]) -> NSTextTableBlock? {
        guard let tableIntent = components.last, case .table(let columns) = tableIntent.kind,
              let rowIntent = components.dropFirst().first else { return nil }
        let row: Int
        switch rowIntent.kind {
        case .tableHeaderRow: row = 0
        case .tableRow(let number): row = number
        default: return nil
        }
        let table = tables[tableIntent.identity] ?? NSTextTable()
        table.numberOfColumns = columns.count
        table.collapsesBorders = true
        tables[tableIntent.identity] = table
        let cell = blockCell(table: table, row: row, column: column, background: style.tableHeaderBackground, padding: 7)
        cell.setWidth(0.5, type: .absoluteValueType, for: .border)
        cell.setBorderColor(NSColor(style.borderColor))
        return cell
    }

    private func blockCell(table: NSTextTable, row: Int, column: Int, background: Color, padding: CGFloat) -> NSTextTableBlock {
        let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        cell.backgroundColor = NSColor(background)
        cell.setWidth(padding, type: .absoluteValueType, for: .padding)
        if row == 0, content.length > 0 {
            cell.setWidth(style.blockSpacing, type: .absoluteValueType, for: .margin, edge: .minY)
        }
        return cell
    }

    private func quoteBlock(identity: Int) -> NSTextTableBlock {
        if let block = quoteBlocks[identity] { return block }
        let table = NSTextTable()
        table.numberOfColumns = 1
        let block = blockCell(table: table, row: 0, column: 0, background: .clear, padding: 0)
        block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
        block.setBorderColor(NSColor(style.accentColor), for: .minX)
        block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
        quoteBlocks[identity] = block
        return block
    }

    private func appendImage(url: URL, alt: String, paragraph: NSParagraphStyle) {
        let description = alt.isEmpty ? url.lastPathComponent : alt
        // HTML and reference-style images can reach the native parser without
        // passing through Markdown's inline link rewriting. Never load a Linux
        // file URL on the Mac. A click goes through the workspace link handler.
        if baseURL?.scheme == "rxcode-workspace" {
            content.append(NSAttributedString(string: description, attributes: [
                .link: resolve(url), .paragraphStyle: paragraph,
                .font: NSFont.systemFont(ofSize: style.bodyFontSize), .foregroundColor: NSColor(style.accentColor)
            ]))
            return
        }
        let attachment = NSTextAttachment()
        if compactImagePlaceholder, let icon = NSImage(systemSymbolName: "photo", accessibilityDescription: description) {
            attachment.attachmentCell = NSTextAttachmentCell(imageCell: icon)
        } else {
            attachment.attachmentCell = NSTextAttachmentCell(textCell: description)
        }
        let text = NSMutableAttributedString(attachment: attachment)
        let range = NSRange(location: content.length, length: text.length)
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        content.append(text)
        images.append(ImageRequest(url: resolve(url), range: range))
    }

    private func append(_ text: String, font: NSFont, color: Color, paragraph: NSParagraphStyle) {
        content.append(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor(color), .paragraphStyle: paragraph
        ]))
    }

    private func resolve(_ url: URL) -> URL {
        if url.scheme != nil { return url.absoluteURL }
        if let baseURL, let resolved = URL(string: url.relativeString, relativeTo: baseURL) { return resolved.absoluteURL }
        let fileURL = URL(fileURLWithPath: url.path)
        var components = URLComponents(url: fileURL, resolvingAgainstBaseURL: true)
        components?.fragment = url.fragment
        return components?.url ?? fileURL
    }

    private static func htmlImage(_ text: String) -> (url: URL, alt: String)? {
        guard let tag = text.wholeMatch(of: #/(?is)\s*<img\b(?<attributes>.*?)\/?>\s*/#) else { return nil }
        let attributes = tag.attributes.matches(of: #/(?i)\s(?<name>src|alt)\s*=\s*(?:"(?<double>[^"]*)"|'(?<single>[^']*)'|(?<unquoted>[^\s>]+))/#)
        var source: String?
        var alt: String?
        for match in attributes {
            let value = match.double ?? match.single ?? match.unquoted
            if match.name.lowercased() == "src" { source = value.map(String.init) }
            else { alt = value.map(String.init) }
        }
        guard let source, !source.isEmpty, let url = URL(string: source) else { return nil }
        return (url, alt ?? "")
    }
}
#endif
