#if os(macOS)
import AppKit
import SwiftUI
import Testing
import RxCodeCore
@testable import RxCodeChatKit

@MainActor
struct InputBarMCPMentionTests {
    @Test func mentionPopupFitsBetweenComposerAndViewportEdges() {
        let above = AtMentionPopupPlacement(
            composerHeight: 100, viewport: CGRect(x: 0, y: -400, width: 640, height: 850)
        )
        #expect(above.height == 320)
        #expect(above.top == -324)

        let below = AtMentionPopupPlacement(
            composerHeight: 100, viewport: CGRect(x: 0, y: -120, width: 640, height: 450)
        )
        #expect(below.top == 104)
        #expect(below.height == 226)

        let shortenedAbove = AtMentionPopupPlacement(
            composerHeight: 100, viewport: CGRect(x: 0, y: -220, width: 640, height: 450)
        )
        #expect(shortenedAbove.height == 216)
        #expect(shortenedAbove.top == -220)
    }

    @Test func categoryArrowsFilterSuggestionsAndNewMentionStartsInAll() async throws {
        let app = NSApplication.shared
        let state = WindowState()
        let bridge = ChatBridge()
        let checkout = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: checkout) }
        try Data().write(to: checkout.appendingPathComponent("CategoryFixture.swift"))
        bridge.workingDirectory = checkout.path
        bridge.mcpMentionNamesHandler = { _ in ["CategoryFixture Worker"] }
        let projectID = UUID()
        bridge.threadMentionCandidatesHandler = {
            [.init(id: "saved-123", projectId: projectID, title: "Review login", createdAt: .now, updatedAt: .now, isPinned: false)]
        }
        bridge.projectMentionCandidatesHandler = {
            [.init(id: "fixture-project", name: "CategoryFixture Workspace", scope: .macWorkspace)]
        }

        let inputEditor = ChatInputEditor()
        let host = NSHostingView(rootView: InputBarView(
            windowState: state, chatBridge: bridge, inputEditor: inputEditor, accessory: EmptyView()
        ) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        let editor = try #require(chipBackground(in: host)?.editor)
        try #require(window.makeFirstResponder(editor))

        func waitUntil(_ condition: () -> Bool, _ comment: Comment) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            try #require(condition(), comment)
        }

        func edit(_ text: String, at cursor: Int? = nil) async throws {
            try await waitUntil({ !inputEditor.isNavigatingMentions }, "The previous mention picker closed")
            try #require(window.makeFirstResponder(editor))
            let previous = NSRange(location: 0, length: editor.string.utf16.count)
            editor.insertText(text, replacementRange: previous)
            if let cursor { editor.setSelectedRange(NSRange(location: cursor, length: 0)) }
            try await waitUntil({ inputEditor.isNavigatingMentions }, "The mention picker opened")
        }

        func arrow(right: Bool) throws {
            let functionKey = right ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey
            let characters = String(UnicodeScalar(functionKey)!)
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: right ? 124 : 123
            ))
            try #require(event.window === window)
            app.sendEvent(event)
        }

        try await edit("@CategoryFixture")
        try arrow(right: true) // All → MCP
        try arrow(right: true) // MCP → Files
        try await waitUntil({ inputEditor.completeMention() }, "The file suggestion is ready")
        #expect(state.inputText == "@CategoryFixture.swift ")

        try await edit("Check @CategoryFixture Wor tomorrow", at: "Check @CategoryFixture Wor".utf16.count)
        try arrow(right: false) // All → Shortcuts
        try arrow(right: false) // Shortcuts → Projects
        try await waitUntil({ inputEditor.completeMention() }, "The project suggestion is ready")
        #expect(state.inputText == "Check @CategoryFixture Workspace tomorrow")
        #expect(state.selectedProjectMentions.map(\.id) == ["fixture-project"])
        #expect(editor.selectedRange().location == "Check @CategoryFixture Workspace ".utf16.count)
        let chips = try #require(inputEditor.mentionChips)
        func highlightsProject() -> Bool {
            let range = (editor.string as NSString).range(of: "@CategoryFixture Workspace")
            return chips.mentionRanges(in: editor.string) == [range]
        }
        try await waitUntil(highlightsProject, "The completed project is highlighted through the last word")
        editor.insertText("🙂 ", replacementRange: NSRange(location: 0, length: 0))
        try await waitUntil(highlightsProject, "The highlight moves when text is inserted before the project")

        try await edit("@CategoryFixture")
        #expect(chips.mentionRanges(in: editor.string).isEmpty)
        try await waitUntil({ inputEditor.completeMention() }, "The MCP suggestion is ready in All")
        #expect(state.inputText == "@CategoryFixture Worker ")

        try await edit("Ask @Review log tomorrow", at: "Ask @Review log".utf16.count)
        for _ in 0..<3 { try arrow(right: true) } // All → MCP → Files → Threads
        try await waitUntil({ inputEditor.completeMention() }, "The thread suggestion is ready")
        let url = ThreadDeepLink(sessionID: "saved-123", projectID: projectID).url.absoluteString
        #expect(state.inputText == "Ask @[Review login](\(url)) tomorrow")
        let expectedCursor = "Ask @[Review login](\(url)) ".utf16.count
        try await waitUntil({
            editor.string == state.inputText && editor.selectedRange().location == expectedCursor
        }, "The insertion point follows the completed thread mention")
        #expect(state.selectedProjectMentions.isEmpty)

        let layout = try #require(editor.layoutManager)
        let container = try #require(editor.textContainer)
        let mention = try #require(ComposerThreadMention.matches(in: state.inputText).first)
        layout.ensureLayout(for: container)
        #expect(mention.label == "@Review login")
        let firstGlyph = layout.glyphIndexForCharacter(at: mention.range.location)
        let lastGlyph = layout.glyphIndexForCharacter(at: NSMaxRange(mention.range) - 1)
        #expect(layout.propertyForGlyph(at: firstGlyph) == .controlCharacter)
        #expect(layout.propertyForGlyph(at: lastGlyph) == .null)

        editor.setSelectedRange(NSRange(location: NSMaxRange(mention.range), length: 0))
        editor.deleteBackward(nil)
        #expect(state.inputText == "Ask  tomorrow")
    }

    @Test func fileMentionsRespectNestedGitIgnoresAndRefreshWhenReopened() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitHelper.readOutput(["init", "-q"], at: root.path)
        try Data("*.log\n!keep.log\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data("private*\n".utf8).write(to: folder.appendingPathComponent(".gitignore"))
        for name in ["tracked.swift", "local file.swift", "private.swift", "debug.log", "keep.log"] {
            try Data().write(to: folder.appendingPathComponent(name))
        }
        _ = try await GitHelper.readOutput(["add", "tracked.swift"], at: folder.path)
        let first = await AtFileSearch(directory: folder.path).search(query: "")
        #expect(first.map(\.relativePath) == ["keep.log", "local file.swift", "tracked.swift"])
        try Data("private*\nlocal*\n".utf8).write(to: folder.appendingPathComponent(".gitignore"))
        let refreshed = await AtFileSearch(directory: folder.path).search(query: "swift")
        #expect(refreshed.map(\.relativePath) == ["tracked.swift"])
    }

    @Test func selectedProjectDrawsInlineChipWithoutMCPServers() throws {
        _ = NSApplication.shared
        let state = WindowState()
        state.inputText = "@agent-skills "
        state.selectedProjectMentions = [
            .init(id: "project", name: "agent-skills", scope: .macWorkspace, utf16Location: 0)
        ]
        let host = NSHostingView(rootView: InputBarView(
            windowState: state, chatBridge: ChatBridge(), accessory: EmptyView()
        ) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let chips = try #require(chipBackground(in: host))
        #expect(chips.editor?.string == state.inputText)
        try expectVisibleChip(chips, in: host)
    }

    @Test func selectedProjectTakesPriorityOverServerPrefix() {
        let chips = ComposerMentionChipBackground()
        chips.mentions = MCPServerMentions(names: ["Agent", "Notion"])
        chips.projects = [
            .init(id: "project", name: "Agent Tools", scope: .macWorkspace, utf16Location: "🙂 ".utf16.count)
        ]
        let text = "🙂 @Agent Tools, @Notion (@Agent Tools)"
        let source = text as NSString
        #expect(chips.mentionRanges(in: text) == [source.range(of: "@Agent Tools"), source.range(of: "@Notion")])
        #expect(chips.mentionRanges(in: "🙂 @Agent Toolshed") == [source.range(of: "@Agent")])
        #expect(chips.mentionRanges(in: "").isEmpty)
    }

    @Test func restoredAndEditedMentionsDrawInlineChips() async throws {
        _ = NSApplication.shared
        let state = WindowState()
        let bridge = ChatBridge()
        bridge.workingDirectory = "/fixture"
        var lookups = 0
        bridge.mcpMentionNamesHandler = { _ in
            lookups += 1
            return ["Notion", "NotionTeam", "git tools"]
        }
        state.inputText = "@NotionTeam use this notion"
        let host = NSHostingView(rootView: InputBarView(
            windowState: state, chatBridge: bridge, accessory: EmptyView()
        ) { EmptyView() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 240),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let chips = try #require(chipBackground(in: host))
        let editor = try #require(chips.editor)
        for _ in 0..<100 where chips.mentions.ranges(in: editor.string).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        host.layoutSubtreeIfNeeded()
        #expect(editor.string == state.inputText)
        #expect(chips.mentions.ranges(in: editor.string) == [NSRange(location: 0, length: 11)])
        try expectVisibleChip(chips, in: host)

        func replaceDraft(with text: String) {
            editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        let previousLookups = lookups
        replaceDraft(with: "@NotionTe")
        for _ in 0..<100 where lookups == previousLookups { try await Task.sleep(for: .milliseconds(10)) }
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(state.inputText == "@NotionTeam ")
        #expect(chips.mentions.ranges(in: state.inputText) == [NSRange(location: 0, length: 11)])
        replaceDraft(with: "🙂 @git tools, @Notion dev@Notion @Notion/file @unknown")
        let text = editor.string as NSString
        #expect(state.inputText == editor.string)
        #expect(chips.mentions.ranges(in: editor.string).map { text.substring(with: $0) } == ["@git tools", "@Notion"])
    }

    private func expectVisibleChip(_ chips: ComposerMentionChipBackground, in host: NSView) throws {
        let rect = host.convert(chips.bounds, from: chips)
        func renderEditor() throws -> Data {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }
        let withChip = try renderEditor()
        chips.isHidden = true
        defer { chips.isHidden = false }
        let withoutChip = try renderEditor()
        #expect(withChip != withoutChip)
    }

    private func chipBackground(in view: NSView) -> ComposerMentionChipBackground? {
        if let chips = view as? ComposerMentionChipBackground { return chips }
        return view.subviews.lazy.compactMap { chipBackground(in: $0) }.first
    }
}
#endif
