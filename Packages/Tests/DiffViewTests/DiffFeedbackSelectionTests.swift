import Testing
@testable import DiffView

@Suite("Diff feedback selection")
struct DiffFeedbackSelectionTests {
    private let lines = DiffComputation.parseUnifiedDiff("""
    @@ -8,3 +12,2 @@
    -first
    -second
    +replacement
     unchanged
    @@ -35 +38 @@
    -before
    +after
    """)

    @Test("One line identifies the correct side of the change")
    func singleLine() throws {
        let removed = try #require(DiffFeedbackSelection(lines: lines, anchor: 2, end: 2))
        let added = try #require(DiffFeedbackSelection(lines: lines, anchor: 3, end: 3))
        #expect(removed.location == "Old line 9")
        #expect(added.location == "New line 12")
        #expect(added.message(filePath: "A.swift", feedback: "  \n\t") == nil)
    }

    @Test("Dragging in either direction quotes just the selected lines in display order")
    func mixedRange() throws {
        let selection = try #require(DiffFeedbackSelection(lines: lines, anchor: 3, end: 1))
        #expect(selection == DiffFeedbackSelection(lines: lines, anchor: 1, end: 3))
        #expect(selection.range == 1...3)
        let message = selection.message(filePath: "Sources/A.swift", feedback: "  Keep both.\n")
        #expect(message == """
        Keep both.

        `Sources/A.swift` · Old 8–9 · New 12
        ```diff
        -first
        -second
        +replacement
        ```
        """)
    }

    @Test("Hunks and metadata bound the selection and cannot start one")
    func boundaries() {
        #expect(DiffFeedbackSelection(lines: lines, anchor: 3, end: 7)?.range == 3...4)
        #expect(DiffFeedbackSelection(lines: lines, anchor: 7, end: 1)?.range == 6...7)
        #expect(DiffFeedbackSelection(lines: lines, anchor: 0, end: 1) == nil)
        #expect(DiffFeedbackSelection(lines: lines, anchor: -1, end: 1) == nil)
        #expect(DiffFeedbackSelection(lines: lines, anchor: 1, end: lines.count) == nil)
        let metadata = DiffLine(text: "\\ No newline at end of file", kind: .meta)
        let split = [lines[1], metadata, lines[3]]
        #expect(DiffFeedbackSelection(lines: split, anchor: 1, end: 1) == nil)
        #expect(DiffFeedbackSelection(lines: split, anchor: 0, end: 2)?.range == 0...0)
    }

    @Test("Git preambles and metadata are excluded while genuine marker-like edits remain selectable")
    func gitMetadata() throws {
        let patch = DiffComputation.parseUnifiedDiff("""
        commit 34af06
            Rename the file
        diff --git a/Old b/New
        similarity index 90%
        rename from Old
        rename to New
        --- a/Old
        +++ b/New
        @@ -19 +21 @@
        --- old
        +++ new
        \\ No newline at end of file
        diff --git a/Logo b/Logo
        Binary files a/Logo and b/Logo differ
        """)
        #expect(patch.prefix(8).allSatisfy { $0.kind == .meta })
        #expect(patch.suffix(3).allSatisfy { $0.kind == .meta })
        let selection = try #require(DiffFeedbackSelection(lines: patch, anchor: 9, end: patch.count - 1))
        #expect(selection.range == 9...10)
        #expect(selection.location == "Old 19 · New 21")
    }

    @Test("Unpositioned edits use display rows and preserve embedded Markdown fences")
    func unnumberedEdit() throws {
        let rows = [
            DiffLine(text: "@@ unmatched change @@", kind: .hunk),
            DiffLine(text: "-```swift", kind: .removed),
            DiffLine(text: "+````", kind: .added),
        ]
        let selection = try #require(DiffFeedbackSelection(lines: rows, anchor: 1, end: 2))
        #expect(selection.location == "Diff rows 2–3")
        let message = try #require(selection.message(filePath: "Docs/Read`me.md", feedback: "Check this fence."))
        #expect(message.contains("``Docs/Read`me.md``"))
        #expect(message.hasSuffix("`````diff\n-```swift\n+````\n`````"))
    }
}
