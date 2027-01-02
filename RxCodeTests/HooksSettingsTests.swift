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

    func testGlobalEditorWorksWithoutProjects() async throws {
        try await exerciseEditor(apply: true, appearance: .darkAqua, global: true)
    }

    func testGlobalHooksRunInEachProjectWithoutChangingLocalProfiles() async throws {
        let f = try await CommitHookFixture.make(in: self)
        let globalID = HookProfile.globalScopeID
        let context = HookProfile(projectId: globalID, name: "Context", bash: .init(command: "basename \"$PWD\""))
        let disabled = HookProfile(projectId: globalID, name: "Disabled", enabled: false, bash: .init(command: "exit 1"))
        let review = HookProfile(projectId: globalID, name: "Review", trigger: .afterSessionStop, action: .codeReview)
        let local = HookProfile(projectId: f.project.id, name: "Local", bash: .init(command: "echo local"))
        let custom = HookProfile(projectId: f.project.id, name: "Custom", trigger: .afterSessionStop, action: .codeReview)
        try await f.app.persistence.saveHookProfiles([context, disabled, review], projectId: globalID)
        try await f.app.persistence.saveHookProfiles([local, custom], projectId: f.project.id)

        let manager = HookManager(controller: f.app.hookController)
        manager.register(UserAddedHook())
        let first = await manager.dispatchSessionStart(.init(project: f.project, sessionKey: UUID().uuidString))
        XCTAssertFalse(first.hasError)
        XCTAssertEqual(first.combinedOutput, "### Hook: Context\n\(f.root.lastPathComponent)\n\n### Hook: Local\nlocal")
        XCTAssertEqual(f.app.hookProfiles(for: f.project.id), [local, custom])
        XCTAssertEqual(f.app.enabledHookProfiles(projectId: f.project.id, trigger: .afterSessionStop), [custom])

        let directory = f.root.appending(path: "AnotherProject")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let second = Project(name: "Added later", path: directory.path)
        f.app.projects.append(second)
        let next = await manager.dispatchSessionStart(.init(project: second, sessionKey: UUID().uuidString))
        XCTAssertEqual(next.combinedOutput, "### Hook: Context\nAnotherProject")
        XCTAssertEqual(f.app.enabledHookProfiles(projectId: second.id, trigger: .afterSessionStop), [review])
        XCTAssertTrue(f.app.enabledHookProfiles(projectId: Project.globalChatID, trigger: .beforeSessionStart).isEmpty)
        f.app.setHookProfiles([], for: globalID)
        XCTAssertEqual(f.app.enabledHookProfiles(projectId: f.project.id, trigger: .beforeSessionStart), [local])
        XCTAssertTrue(f.app.enabledHookProfiles(projectId: second.id, trigger: .beforeSessionStart).isEmpty)
    }

    func testGlobalCommitCheckBlocksProjectChecks() async throws {
        let f = try await CommitHookFixture.make(in: self)
        var global = f.bash("Global check", "echo stopped; exit 1")
        global.projectId = HookProfile.globalScopeID
        let local = f.bash("Local check", "exit 0")
        try await f.app.persistence.saveHookProfiles([global], projectId: global.projectId)
        f.app.setHookProfiles([local], for: f.project.id)
        XCTAssertFalse(f.app.hooksReadyForExecution(projectId: f.project.id))
        await f.app.loadHooksForExecution(projectId: f.project.id)
        XCTAssertTrue(f.app.hooksReadyForExecution(projectId: f.project.id))
        let run = GitCommitHookRun(hooks: f.app.enabledHookProfiles(projectId: f.project.id, trigger: .beforeCommit))
        XCTAssertEqual(run.hooks, [global, local])
        let passed = await f.run(run)
        XCTAssertFalse(passed)
        XCTAssertEqual(run.index, 0)
        XCTAssertTrue(run.failure?.contains("stopped") == true)
    }

    private func exerciseEditor(apply: Bool, appearance: NSAppearance.Name, global: Bool = false) async throws {
        let persistence = MockAppStatePersistence()
        let state = AppState(persistence: persistence, startBackgroundServices: false)
        let first = Project(name: "Film Studio", path: "/Projects/film-studio")
        let selected = Project(name: "RxCode", path: "/Projects/RxCode")
        state.projects = global ? [] : [first, selected,
                          Project(name: "Lyric Studio", path: "/Projects/lyrics-translation"),
                          Project(name: "FineText", path: "/Projects/fine-text")]
        let scopeID = global ? HookProfile.globalScopeID : selected.id
        let hooks = [
            HookProfile(projectId: scopeID, name: "Lint", trigger: .beforeSessionStop, bash: .init(command: "git diff --check")),
            HookProfile(projectId: scopeID, name: "Project context"),
            HookProfile(projectId: scopeID, name: "Code Review", trigger: .afterSessionStop, action: .codeReview),
            HookProfile(projectId: scopeID, name: "Send Message", enabled: false, trigger: .afterSessionStop, action: .sendMessage)
        ]
        try await persistence.saveHookProfiles(hooks, projectId: scopeID)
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
        if apply && !global { try await capture(sheet, name: "Hook scopes") }
        let choose = try await button(global ? "hook-global" : "hook-project-\(selected.id)", in: window, sheet: true)
        XCTAssertEqual(choose.accessibilityPerformPress?(), true)
        try await capture(sheet, name: global ? "Global hook editor" : (apply ? "Hook editor dark" : "Hook editor light"))
        let duplicate = try await button(String(localized: "Duplicate Hook"), in: window, sheet: true)
        let frame = try XCTUnwrap(duplicate.accessibilityFrame?())
        XCTAssertGreaterThan(sheet.frame.maxY - frame.midY, 48)
        XCTAssertEqual(state.hookProfiles(for: scopeID), hooks)
        XCTAssertEqual(duplicate.accessibilityPerformPress?(), true)
        XCTAssertEqual(state.hookProfiles(for: scopeID), hooks)
        let action = try await button(apply ? String(localized: "Apply") : String(localized: "Cancel"), in: window, sheet: true)
        XCTAssertEqual(action.accessibilityPerformPress?(), true)
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(state.hookProfilesByProject[first.id])
        XCTAssertNil(state.hookProfilesByProject[global ? selected.id : HookProfile.globalScopeID])
        let result = state.hookProfiles(for: scopeID)
        if apply {
            XCTAssertEqual(result.count, hooks.count + 1)
            XCTAssertTrue(result.allSatisfy { $0.projectId == scopeID })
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
        let globalID = HookProfile.globalScopeID
        let globalSession = HookProfile(projectId: globalID, name: "Workspace context")
        var globalCheck = first
        globalCheck.projectId = globalID
        f.app.setHookProfiles([globalSession, globalCheck], for: globalID)
        f.app.setHookProfiles([session, second, lint, chat], for: f.project.id)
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
        let globalEdit = try await button("git-global-commit-hooks", in: window, sheet: true)
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await capture(sheet, name: "Commit dialog")
        XCTAssertEqual(globalEdit.accessibilityPerformPress?(), true)
        let save = try await button(String(localized: "Apply"), in: sheet, sheet: true)
        try await capture(try XCTUnwrap(sheet.attachedSheet), name: "Global commit hooks")
        XCTAssertEqual(save.accessibilityPerformPress?(), true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(f.app.hookProfiles(for: globalID).first, globalSession)
        XCTAssertEqual(f.app.hookProfiles(for: f.project.id), [session, second, lint, chat])
        let edit = try await button("git-commit-hooks", in: window, sheet: true)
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
        f.app.setHookProfiles([session], for: f.project.id)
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
