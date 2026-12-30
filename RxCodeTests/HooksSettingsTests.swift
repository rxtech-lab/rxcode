import AppKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class HooksSettingsTests: XCTestCase {
    func testManageHooksChoosesProjectBeforeEditingAndAppliesOnlyToThatProject() async throws {
        try await exerciseEditor(apply: true, appearance: .darkAqua)
    }

    func testCancellingProjectHooksLeavesDraftUnapplied() async throws {
        try await exerciseEditor(apply: false, appearance: .aqua)
    }

    private func exerciseEditor(apply: Bool, appearance: NSAppearance.Name) async throws {
        let persistence = MockAppStatePersistence()
        let state = AppState(persistence: persistence, startBackgroundServices: false)
        let first = Project(name: "Film Studio", path: "/Projects/film-studio")
        let selected = Project(name: "RxCode", path: "/Projects/RxCode")
        state.projects = [first, selected,
                          Project(name: "Lyric Studio", path: "/Projects/lyrics-translation"),
                          Project(name: "FineText", path: "/Projects/fine-text")]
        let hooks = [
            HookProfile(projectId: selected.id, name: "Lint", trigger: .beforeSessionStop),
            HookProfile(projectId: selected.id, name: "Project context"),
            HookProfile(projectId: selected.id, name: "Code Review", trigger: .afterSessionStop, action: .codeReview),
            HookProfile(projectId: selected.id, name: "Send Message", enabled: false, trigger: .afterSessionStop, action: .sendMessage)
        ]
        try await persistence.saveHookProfiles(hooks, projectId: selected.id)
        let previousTheme = ThemeStore.shared.current
        ThemeStore.shared.current = .claude
        defer { ThemeStore.shared.current = previousTheme }

        let root = HooksSettingsSection().environment(state).appThemeForeground()
            .padding(24).frame(width: 940, height: 680)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.appearance = NSAppearance(named: appearance)
        window.isReleasedWhenClosed = false
        window.center()
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)

        let manage = try await button("manage-hooks", in: window)
        XCTAssertTrue(state.hookProfilesByProject.isEmpty)
        XCTAssertEqual(manage.accessibilityPerformPress?(), true)
        let presentationDeadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < presentationDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.appearance = window.appearance
        sheet.makeKey()
        XCTAssertTrue(state.hookProfilesByProject.isEmpty)
        XCTAssertGreaterThanOrEqual(sheet.frame.height, 560)
        if apply { try await capture(sheet, name: "Hook projects") }
        let choose = try await button("hook-project-\(selected.id)", in: window, sheet: true)
        XCTAssertEqual(choose.accessibilityPerformPress?(), true)
        try await capture(sheet, name: apply ? "Hook editor dark" : "Hook editor light")
        let duplicate = try await button(String(localized: "Duplicate Hook"), in: window, sheet: true)
        let frame = try XCTUnwrap(duplicate.accessibilityFrame?())
        XCTAssertGreaterThan(sheet.frame.maxY - frame.midY, 48)
        XCTAssertEqual(state.hookProfiles(for: selected.id), hooks)
        XCTAssertEqual(duplicate.accessibilityPerformPress?(), true)
        XCTAssertEqual(state.hookProfiles(for: selected.id), hooks)
        let action = try await button(apply ? String(localized: "Apply") : String(localized: "Cancel"), in: window, sheet: true)
        XCTAssertEqual(action.accessibilityPerformPress?(), true)
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(state.hookProfilesByProject[first.id])
        let result = state.hookProfiles(for: selected.id)
        if apply {
            XCTAssertEqual(result.count, hooks.count + 1)
            XCTAssertTrue(result.allSatisfy { $0.projectId == selected.id })
            XCTAssertTrue(result.contains { $0.name == "Lint (copy)" })
        } else {
            XCTAssertEqual(result, hooks)
        }
    }

    private func button(_ name: String, in window: NSWindow, sheet: Bool = false) async throws -> AnyObject {
        func findButton() -> AnyObject? {
            var elements: [AnyObject] = (sheet ? window.attachedSheet : window).map { [$0] } ?? []
            while let element = elements.popLast() {
                if element.accessibilityIdentifier?() == name ||
                    (element.accessibilityRole?() == .button &&
                        (element.accessibilityLabel?() == name || element.accessibilityTitle?() == name)) {
                    return element
                }
                if let children = element.accessibilityChildren?() {
                    elements.append(contentsOf: children.map { $0 as AnyObject })
                }
            }
            return nil
        }
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let match = findButton() { return match }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(findButton(), "Missing button \(name)")
    }

    private func capture(_ window: NSWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(450))
        let content = try XCTUnwrap(window.contentView)
        let view = content.superview ?? content
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension HooksSettingsTests {
    @Observable final class CommitDraft {
        var presented = false
        var message = "feat: add a search result limit"
    }

    func testCommitDialogKeepsDraftOnFailureAndCommitsAfterRetry() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let repository = RepositoryStatus()
        let watcher = Task { await repository.observe(f.root.path) }
        defer { watcher.cancel() }
        let draft = CommitDraft()
        let first = f.bash("Check staged files", "git diff --cached --check")
        let second = f.bash("Run unit tests", "echo 'Running SearchTests…'; sleep 2; echo 'SearchTests failed'; exit 1")
        let lint = HookProfile(projectId: f.project.id, name: "Flowcy Lint", trigger: .beforeCommit, action: .lint)
        let chat = HookProfile(projectId: f.project.id, name: "Agent Chat", trigger: .beforeCommit, action: .agentChat, agentChat: .init())
        let session = HookProfile(projectId: f.project.id, name: "Session context")
        f.app.setHookProfiles([session, first, second, lint, chat], for: f.project.id)
        let root = Color.clear.frame(width: 1000, height: 760)
            .sheet(isPresented: Bindable(draft).presented) {
                GitCommitSheet(tree: f.tree, message: Bindable(draft).message, inspectorProject: f.project)
                    .environment(f.app).environment(repository).appThemeForeground()
            }
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        draft.presented = true
        let edit = try await button("git-commit-hooks", in: window, sheet: true)
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await capture(sheet, name: "Commit dialog")
        XCTAssertEqual(edit.accessibilityPerformPress?(), true)
        let apply = try await button(String(localized: "Apply"), in: sheet, sheet: true)
        let editor = try XCTUnwrap(sheet.attachedSheet)
        try await capture(editor, name: "Before Commit editor")
        let duplicate = try await button(String(localized: "Duplicate Hook"), in: sheet, sheet: true)
        let frame = try XCTUnwrap(duplicate.accessibilityFrame?())
        XCTAssertGreaterThan(editor.frame.maxY - frame.midY, 48)
        XCTAssertEqual(apply.accessibilityPerformPress?(), true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(f.app.hookProfiles(for: f.project.id).first, session)
        let submit = try await button("git-commit-submit", in: window, sheet: true)
        XCTAssertEqual(submit.accessibilityPerformPress?(), true)
        _ = try await button("git-commit-hook-action", in: window, sheet: true)
        try await Task.sleep(for: .milliseconds(500))
        try await capture(sheet, name: "Checks running")
        let back = try await button(String(localized: "Back to Commit"), in: window, sheet: true)
        try await capture(sheet, name: "Check failed")
        let before = await GitHelper.headCommit(at: f.root.path)
        XCTAssertNil(before)
        XCTAssertEqual(draft.message, "feat: add a search result limit")
        XCTAssertEqual(back.accessibilityPerformPress?(), true)
        f.app.setHookProfiles([session, first], for: f.project.id)
        try await Task.sleep(for: .milliseconds(250))
        let retry = try await button("git-commit-submit", in: window, sheet: true)
        XCTAssertEqual(retry.accessibilityPerformPress?(), true)
        let deadline = ContinuousClock.now + .seconds(8)
        while draft.presented, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertFalse(draft.presented)
        XCTAssertEqual(draft.message, "")
        let committed = try await GitHelper.readOutput(["log", "-1", "--format=%s"], at: f.root.path)
        XCTAssertEqual(committed, "feat: add a search result limit\n")
    }
}
