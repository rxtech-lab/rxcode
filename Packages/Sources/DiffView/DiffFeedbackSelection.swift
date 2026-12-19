import Foundation

/// A contiguous selection in display order, limited to one diff hunk.
nonisolated struct DiffFeedbackSelection: Equatable, Sendable {
    let range: ClosedRange<Int>
    private let rows: ArraySlice<DiffLine>

    init?(lines: [DiffLine], anchor: Int, end: Int) {
        guard lines.indices.contains(anchor), lines.indices.contains(end) else { return nil }
        var last: Int?
        for index in stride(from: anchor, through: end, by: anchor <= end ? 1 : -1) {
            let kind = lines[index].kind
            guard kind != .meta, kind != .hunk else { break }
            last = index
        }
        guard let last else { return nil }
        range = min(anchor, last)...max(anchor, last)
        rows = lines[range]
    }

    var location: String {
        let old = rows.compactMap(\.oldLineNumber)
        let new = rows.compactMap(\.newLineNumber)
        switch (old.isEmpty, new.isEmpty) {
        case (false, false):
            return "Old \(Self.span(old)) · New \(Self.span(new))"
        case (false, true):
            return "Old \(old.count == 1 ? "line" : "lines") \(Self.span(old))"
        case (true, false):
            return "New \(new.count == 1 ? "line" : "lines") \(Self.span(new))"
        case (true, true):
            // Unanchored edit previews have display positions only.
            let first = range.lowerBound + 1
            return range.count == 1 ? "Diff row \(first)" : "Diff rows \(first)–\(range.upperBound + 1)"
        }
    }

    func message(filePath: String, feedback: String) -> String? {
        let comment = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !comment.isEmpty else { return nil }
        // A code review can mention a slash command without invoking it.
        let note = comment.hasPrefix("/") ? "Feedback: \(comment)" : comment
        let diff = rows.map(\.text).joined(separator: "\n")
        let fence = Self.delimiter(for: diff, minimum: 3)
        let ticks = Self.delimiter(for: filePath, minimum: 1)
        let path = filePath.hasPrefix("`") || filePath.hasSuffix("`") ? " \(filePath) " : filePath
        return """
        \(note)

        \(ticks)\(path)\(ticks) · \(location)
        \(fence)diff
        \(diff)
        \(fence)
        """
    }

    private static func span(_ numbers: [Int]) -> String {
        guard let first = numbers.first, let last = numbers.last else { return "" }
        return first == last ? "\(first)" : "\(first)–\(last)"
    }

    /// A Markdown delimiter must outlast any run of backticks in the quoted text.
    private static func delimiter(for text: String, minimum: Int) -> String {
        var length = minimum
        var run = 0
        for byte in text.utf8 {
            run = byte == UInt8(ascii: "`") ? run + 1 : 0
            length = max(length, run + 1)
        }
        return String(repeating: "`", count: length)
    }
}
