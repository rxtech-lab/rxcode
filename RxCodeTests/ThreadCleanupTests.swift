import AppKit
import Darwin
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class ThreadCleanupTests: XCTestCase {
    func testCleanupHookOnlyTrashesIdleManagedFoldersAfterSuccessfulStop() async throws {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "Example", path: "/Users/example/repo")
        let key = UUID().uuidString
        let turn = UUID()
        let users = (0..<4).map { _ in ChatMessage(role: .user, content: "Build") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        app.projects = [project, Project(name: "Protected", path: folders[2].path)]
        app.updateState(key) {
            $0.messages = Array(users.prefix(3))
            $0.lastTurnID = turn
        }
        app.updateState("other") {
            $0.messages = [users[1], users[3]]
            $0.isStreaming = true
        }
        let action = HookAction.clearThreadTemporaryFiles
        let profile = HookProfile(projectId: project.id, name: action.displayName,
                                  trigger: try XCTUnwrap(action.fixedTrigger), action: action)
        XCTAssertEqual(profile.trigger, .afterSessionStop)
        XCTAssertEqual(try JSONDecoder().decode(HookProfile.self, from: JSONEncoder().encode(profile)), profile)
        let manager = HookManager(controller: app.hookController)
        manager.register(try XCTUnwrap(app.hookManager.hooks.first { $0 is ThreadCleanupHook }))
        func stop(_ reason: SessionEndReason = .completed, error: Bool = false, queued: Bool = false) async {
            _ = await manager.dispatchAfterSessionEnd(SessionEndPayload(
                project: project, sessionKey: key, sessionId: "provider-id", reason: reason,
                turnDidError: error, lastAssistantText: "", hasQueuedFollowups: queued, deliveryID: turn.uuidString
            ))
        }

        var disabled = profile
        disabled.enabled = false
        app.hookProfilesByProject[project.id] = [disabled]
        await stop()
        app.hookProfilesByProject[project.id] = [profile]
        await stop(.cancelled)
        await stop(error: true)
        await stop(queued: true)
        app.updateState(key) { $0.liveBackgroundTaskIds = ["build"] }
        await stop()
        app.updateState(key) {
            $0.liveBackgroundTaskIds = []
            $0.lastTurnID = UUID()
        }
        await stop()
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(app.sessionStates[key]?.messages.count, 3)

        app.updateState(key) { $0.lastTurnID = turn }
        await stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[0].path))
        XCTAssertTrue(folders.dropFirst().allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        await stop()
        let cards = app.threadStore.loadHookCards(sessionId: key)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.result, "Moved 1 scratch folder to Trash.")
    }

    func testCleanupRequiresLiveThreadSelectionAndConfirmation() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let user = ChatMessage(role: .user, content: "Build")
        let folder = ThreadTemporaryFiles().workspace(for: user.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        state.sessionIdRedirect["pending-test"] = "test"
        state.updateState("test") {
            $0.messages = [user, ChatMessage(role: .assistant)]
            $0.isStreaming = true
            $0.activeStreamId = UUID()
        }
        XCTAssertNil(state.cleanupScope(for: "test"))
        let listing = try await state.ideHandleToolCall(name: "ide__list_thread_temp_files", arguments: .object([:]), sessionKey: "pending-test")
        let text = try XCTUnwrap(listing["content"]?[0]?["text"]?.stringValue)
        let result = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        XCTAssertEqual(result["items"]?[0]?["path"]?.stringValue, folder.path)
        let id = try XCTUnwrap(result["items"]?[0]?["id"]?.stringValue)
        for args: JSONValue in [.object(["ids": .array([.string(folder.path)])]),
                                .object(["ids": .array([.string(id)]), "session_id": .string("other")])] {
            do {
                _ = try await state.ideHandleToolCall(name: "ide__clean_thread_temp_files", arguments: args, sessionKey: "test")
                XCTFail("Untrusted request accepted")
            } catch IDEToolError.invalidArguments { }
        }
        XCTAssertTrue(state.agentPrompts.confirmations.isEmpty)
        let request = Task {
            try await state.ideHandleToolCall(
                name: "ide__clean_thread_temp_files", arguments: .object(["ids": .array([.string(id)])]), sessionKey: "pending-test"
            )
        }
        defer { request.cancel() }
        for _ in 0..<100 where state.agentPrompts.confirmations.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let prompt = try XCTUnwrap(state.agentPrompts.confirmations.first)
        XCTAssertTrue(prompt.request.isDestructive)
        XCTAssertTrue(prompt.request.message?.contains(folder.path) == true)
        state.resolveAgentConfirmation(id: prompt.id, confirmed: false)
        let cancelled = try await request.value
        XCTAssertTrue(cancelled["content"]?[0]?["text"]?.stringValue?.contains("cancelled") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        state.updateState("test") { $0.isStreaming = false }
        XCTAssertNotNil(state.cleanupScope(for: "test"))
    }
}

extension ThreadCleanupTests {
    func testSettingsListsSavedAndLiveThreadsAndRechecksActivity() async throws {
        let storage = MockAppStatePersistence()
        let state = AppState(persistence: storage, startBackgroundServices: false)
        state.isInitialized = true
        let project = Project(name: "Example", path: "/Users/example/repo")
        state.projects = [project]
        let users = (0..<4).map { _ in ChatMessage(role: .user, content: "Build") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let saved = ChatSession(id: "saved", projectId: project.id, title: "Saved", messages: Array(users.prefix(2)))
        let live = ChatSession(id: "live", projectId: project.id, title: "Live", messages: [users[2]])
        state.allSessionSummaries = [saved.summary, live.summary]
        await storage.stubFullSession(saved)
        state.updateState(live.id) { $0.messages = live.messages }
        state.updateState("busy") {
            $0.messages = [users[3]]
            $0.liveBackgroundTaskIds = ["build"]
        }
        let catalog = await SettingsThreadCleanup(states: [state])
        let rows = await catalog.scan { _, _ in }
        XCTAssertEqual(rows.map(\.title), ["Saved", "Live"])
        XCTAssertEqual(rows.map(\.items.count), [2, 1])
        XCTAssertNil(state.sessionStates[saved.id])
        state.updateState(live.id) { $0.isStreaming = true }
        state.updateState("busy") { $0.messages.append(contentsOf: saved.messages) }
        let deleted = await catalog.delete(rows)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSettingsClearsOnlyConfirmedItemsAndSkipsReplacements() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.isInitialized = true
        let users = (0..<3).map { _ in ChatMessage(role: .user, content: "Build") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for (index, folder) in folders.enumerated() {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            state.updateState("thread-\(index)") { $0.messages = [users[index]] }
        }
        let catalog = await SettingsThreadCleanup(states: [state])
        let rows = await catalog.scan { _, _ in }
        XCTAssertEqual(rows.count, 3)
        let first = try XCTUnwrap(rows.first { $0.id.session == "thread-0" })
        let one = await catalog.delete([first])
        XCTAssertEqual(one, Set(first.items.map(\.id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[1].path))
        try FileManager.default.removeItem(at: folders[2])
        try FileManager.default.createDirectory(at: folders[2], withIntermediateDirectories: false)
        let all = await catalog.delete(rows)
        XCTAssertEqual(all.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[1].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[2].path))
    }

    func testConfirmThreadCleanupDeletionReturnsBusyWhenBackgroundWorkStarts() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let threadID = "thread-busy-recheck"
        let users = (0..<2).map { _ in ChatMessage(role: .user, content: "Run build") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        state.updateState(threadID) { $0.messages = users }

        let scope = try XCTUnwrap(state.cleanupScope(for: threadID))
        let captured = await scope.items()
        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(state.sessionActivity[threadID]?.hasBackgroundTasks, false)

        // Start background work after capturing two selected items while idle.
        state.updateState(threadID) { $0.liveBackgroundTaskIds = ["bg-task-1"] }
        XCTAssertEqual(state.sessionActivity[threadID]?.hasBackgroundTasks, true)

        let result = await state.confirmThreadCleanupDeletion(
            captured,
            for: threadID,
            currentSessionID: threadID
        )

        XCTAssertEqual(result, .threadBusy)
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        // Finishing background work flips SessionActivity back without adding a new message.
        let lastID = state.sessionActivity[threadID]?.lastMessageId
        state.updateState(threadID) { $0.liveBackgroundTaskIds = [] }
        XCTAssertEqual(state.sessionActivity[threadID]?.hasBackgroundTasks, false)
        XCTAssertEqual(state.sessionActivity[threadID]?.lastMessageId, lastID)
        XCTAssertNotNil(state.cleanupScope(for: threadID))
    }

    func testConfirmThreadCleanupDeletionReturnsThreadChangedOnSwitch() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let threadID = "thread-a"
        let user = ChatMessage(role: .user, content: "Build")
        let folder = ThreadTemporaryFiles().workspace(for: user.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        state.updateState(threadID) { $0.messages = [user] }

        let captured = await try XCTUnwrap(state.cleanupScope(for: threadID)).items()
        XCTAssertEqual(captured.count, 1)

        let switched = await state.confirmThreadCleanupDeletion(
            captured,
            for: threadID,
            currentSessionID: "thread-b"
        )
        let cleared = await state.confirmThreadCleanupDeletion(
            captured,
            for: threadID,
            currentSessionID: nil
        )

        XCTAssertEqual(switched, .threadChanged)
        XCTAssertEqual(cleared, .threadChanged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testDismissThreadCleanupComparesUnorderedSetAndResetsOnChangeOrRelaunch() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let threadID = "thread-dismiss"
        let users = (0..<3).map { _ in ChatMessage(role: .user, content: "Check") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for folder in folders.prefix(2) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        state.updateState(threadID) { $0.messages = Array(users.prefix(2)) }

        let initial = await try XCTUnwrap(state.cleanupScope(for: threadID)).items()
        XCTAssertEqual(initial.count, 2)
        state.dismissThreadCleanup(for: threadID, items: initial)

        // Different order keeps the dismissal in effect.
        XCTAssertTrue(state.isThreadCleanupDismissed(for: threadID, items: Array(initial.reversed())))

        // Adding an eligible item ends the dismissal.
        try FileManager.default.createDirectory(at: folders[2], withIntermediateDirectories: false)
        state.updateState(threadID) { $0.messages = users }
        let expanded = await try XCTUnwrap(state.cleanupScope(for: threadID)).items()
        XCTAssertEqual(expanded.count, 3)
        XCTAssertFalse(state.isThreadCleanupDismissed(for: threadID, items: expanded))

        // Replacing an item at the same path ends the dismissal.
        state.dismissThreadCleanup(for: threadID, items: expanded)
        XCTAssertTrue(state.isThreadCleanupDismissed(for: threadID, items: expanded))
        try FileManager.default.removeItem(at: folders[0])
        try FileManager.default.createDirectory(at: folders[0], withIntermediateDirectories: false)
        let replaced = await try XCTUnwrap(state.cleanupScope(for: threadID)).items()
        XCTAssertEqual(replaced.count, 3)
        XCTAssertFalse(state.isThreadCleanupDismissed(for: threadID, items: replaced))

        // Fresh AppState (app relaunch) does not retain in-memory dismissal.
        let relaunched = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        XCTAssertFalse(relaunched.isThreadCleanupDismissed(for: threadID, items: initial))
    }

    func testConfirmThreadCleanupDeletionPartialAndFullCleanupNotifiesRevision() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let threadID = "thread-delete-revision"
        let users = (0..<2).map { _ in ChatMessage(role: .user, content: "Scratch") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let output = folders[0].appending(component: "output.txt")
        try Data("scratch output".utf8).write(to: output)
        let handle = try FileHandle(forReadingFrom: output)
        defer { try? handle.close() }
        state.updateState(threadID) { $0.messages = users }

        let initial = await try XCTUnwrap(state.cleanupScope(for: threadID)).items()
        XCTAssertEqual(initial.count, 2)
        let firstRevision = state.threadCleanupRevision(for: threadID)

        // Replace one folder before confirming so item-level validation skips it (partial cleanup).
        let replacedItem = try XCTUnwrap(initial.first { $0.url.standardizedFileURL == folders[1].standardizedFileURL })
        let intactItem = try XCTUnwrap(initial.first { $0.url.standardizedFileURL == folders[0].standardizedFileURL })
        try FileManager.default.removeItem(at: folders[1])
        try FileManager.default.createDirectory(at: folders[1], withIntermediateDirectories: false)

        let partial = await state.confirmThreadCleanupDeletion(initial, for: threadID, currentSessionID: threadID)
        XCTAssertEqual(partial, .deleted([intactItem]))
        // A file moved with its parent folder to Trash would still have a directory entry.
        var info = stat()
        XCTAssertEqual(fstat(handle.fileDescriptor, &info), 0)
        XCTAssertEqual(info.st_nlink, 0)
        XCTAssertGreaterThan(state.threadCleanupRevision(for: threadID), firstRevision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folders[1].path))
        XCTAssertNotEqual(replacedItem.id, "")

        // Refresh and delete the remaining eligible item (full cleanup).
        let remaining = await try XCTUnwrap(state.cleanupScope(for: threadID)).items()
        XCTAssertEqual(remaining.count, 1)
        let secondRevision = state.threadCleanupRevision(for: threadID)
        let full = await state.confirmThreadCleanupDeletion(remaining, for: threadID, currentSessionID: threadID)
        XCTAssertEqual(full, .deleted(remaining))
        XCTAssertGreaterThan(state.threadCleanupRevision(for: threadID), secondRevision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[1].path))
        let afterFull = await try XCTUnwrap(state.cleanupScope(for: threadID)).items()
        XCTAssertTrue(afterFull.isEmpty)
    }

    func testSharedCardAndNarrowLayoutAccessibilityAndScreenshots() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "RxCode", path: "/Users/example/RxCode")
        state.projects = [project]
        let windowState = WindowState()
        windowState.selectedProject = project
        let threadID = "thread-visual-\(UUID().uuidString)"
        windowState.currentSessionId = threadID

        let users = [
            ChatMessage(role: .user, content: "Inspect the above-input diff banner and move temporary file cleanup beside it."),
            ChatMessage(role: .user, content: "Make sure narrow widths drop the optional size first and then wrap below the diff summary.")
        ]
        let replies = [
            ChatMessage(role: .assistant, content: "Updated the shared above-input card so View Diff, Review Files…, and Not now appear as separate controls in the same row."),
            ChatMessage(role: .assistant, content: "Added responsive narrow-width wrapping and preserved the existing Temporary Files review sheet and confirmation flow.")
        ]
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for (index, folder) in folders.enumerated() {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let payload = Data(repeating: UInt8(65 + index), count: (index + 1) * 48_000)
            try payload.write(to: folder.appending(component: "artifact-\(index + 1).log"))
        }

        let transcript = [users[0], replies[0], users[1], replies[1]]
        state.updateState(threadID) { $0.messages = transcript }
        for fileIndex in 1...3 {
            let hunks = [PreviewFile.EditHunk(
                oldString: "let old\(fileIndex) = true\n",
                newString: "let new\(fileIndex) = true\nlet extra\(fileIndex) = 1\n",
                newLineOffset: 10
            )]
            state.threadStore.appendFileEdit(
                sessionId: threadID,
                path: "/Users/example/RxCode/Sources/File\(fileIndex).swift",
                hunks: hunks,
                containsWrite: false
            )
        }
        state.threadFileEditsRevision += 1

        let bridge = ChatBridge()
        state.setupChatBridge(bridge, for: windowState)
        bridge.messages = transcript

        let previousTheme = ThemeStore.shared.current
        ThemeStore.shared.current = .claude
        defer { ThemeStore.shared.current = previousTheme }

        let root = ChatView(leadingInputAccessory: {
            ChatModelControls()
        }, inputAccessory: {
            EmptyView()
        }, aboveInputAccessory: {
            VStack(spacing: 8) {
                AgentConfirmationBanner()
                PermissionQueueBanner()
                ThreadComposerBanner()
            }
        }, composerFooter: {
            EmptyView()
        }, statusAccessory: {
            EmptyView()
        })
        .environment(state)
        .environment(windowState)
        .environment(bridge)
        .appThemeForeground()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = NSHostingController(rootView: root)
        window.setContentSize(NSSize(width: 900, height: 640))
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.center()
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        var axRole: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &axRole)

        // Wait for all three sibling controls and size readout on the shared card.
        let diffButton = try await waitForElement(identifier: "thread-diff-banner", in: window)
        let reviewButton = try await waitForElement(identifier: "thread-cleanup-review", in: window)
        let dismissButton = try await waitForElement(identifier: "thread-cleanup-dismiss", in: window)

        XCTAssertEqual(diffButton.accessibilityRole?(), .button)
        XCTAssertEqual(reviewButton.accessibilityRole?(), .button)
        XCTAssertEqual(dismissButton.accessibilityRole?(), .button)
        XCTAssertTrue(diffButton.isAccessibilityEnabled?() ?? false)
        XCTAssertTrue(reviewButton.isAccessibilityEnabled?() ?? false)
        XCTAssertTrue(dismissButton.isAccessibilityEnabled?() ?? false)
        XCTAssertFalse(containsElement(diffButton, targetIdentifier: "thread-cleanup-review"))
        XCTAssertFalse(containsElement(diffButton, targetIdentifier: "thread-cleanup-dismiss"))
        XCTAssertFalse(containsElement(reviewButton, targetIdentifier: "thread-cleanup-dismiss"))

        let diffText = accessibilityText(of: diffButton)
        let reviewText = accessibilityText(of: reviewButton)
        let dismissText = accessibilityText(of: dismissButton)
        XCTAssertTrue(diffText.contains("View Diff"), diffText)
        XCTAssertTrue(diffText.contains("3 files changed"), diffText)
        XCTAssertTrue(reviewText.contains("Review Files…"), reviewText)
        XCTAssertTrue(reviewText.contains("2 temporary items"), reviewText)
        XCTAssertTrue(dismissText.contains("Not now"), dismissText)

        // Wait briefly for du size measurement to populate on the wide card.
        let sizeDeadline = ContinuousClock.now + .seconds(3)
        while !accessibilityText(of: reviewButton).contains("KB"), ContinuousClock.now < sizeDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let wideDiffFrame = try XCTUnwrap(diffButton.accessibilityFrame?())
        let wideReviewFrame = try XCTUnwrap(reviewButton.accessibilityFrame?())
        let wideDismissFrame = try XCTUnwrap(dismissButton.accessibilityFrame?())
        XCTAssertEqual(wideDiffFrame.midY, wideReviewFrame.midY, accuracy: 8)
        XCTAssertEqual(wideReviewFrame.midY, wideDismissFrame.midY, accuracy: 8)
        try await capture(window, name: "thread-cleanup-shared-card")

        // Minimum supported window width (560pt) with a permission prompt, diff summary, and cleanup together.
        let request = PermissionRequest(
            id: "perm-narrow-1",
            toolName: "Bash",
            toolInput: ["command": "swift test"],
            runToken: "run-1",
            sessionId: threadID
        )
        windowState.pendingPermissions = [request]
        window.setContentSize(NSSize(width: 560, height: 520))
        try await Task.sleep(for: .milliseconds(350))

        let permissionButton = try await waitForButton(containing: "permission request pending", in: window)
        let narrowDiffButton = try await waitForElement(identifier: "thread-diff-banner", in: window)
        let narrowReviewButton = try await waitForElement(identifier: "thread-cleanup-review", in: window)
        let narrowDismissButton = try await waitForElement(identifier: "thread-cleanup-dismiss", in: window)
        let inputBox = try await waitForElement(identifier: "chat-input-text-view", in: window)

        let permFrame = try XCTUnwrap(permissionButton.accessibilityFrame?())
        let narrowDiffFrame = try XCTUnwrap(narrowDiffButton.accessibilityFrame?())
        let narrowReviewFrame = try XCTUnwrap(narrowReviewButton.accessibilityFrame?())
        let narrowDismissFrame = try XCTUnwrap(narrowDismissButton.accessibilityFrame?())
        let inputFrame = try XCTUnwrap(inputBox.accessibilityFrame?())

        // In AppKit screen coordinates, higher Y is visually higher on screen.
        XCTAssertGreaterThanOrEqual(permFrame.minY, narrowDiffFrame.maxY - 2, "Permission prompt must sit above the diff/cleanup card")
        XCTAssertGreaterThan(narrowDiffFrame.minY, narrowReviewFrame.midY, "Cleanup controls should wrap below diff summary at narrow width")
        XCTAssertGreaterThanOrEqual(narrowReviewFrame.minY, inputFrame.maxY - 2, "Banners must stay above the message box")
        XCTAssertGreaterThanOrEqual(inputFrame.height, 20, "Message box must remain usable")
        XCTAssertGreaterThanOrEqual(inputFrame.width, 200, "Message box must remain usable")
        XCTAssertFalse(narrowDiffFrame.intersects(narrowReviewFrame))
        XCTAssertFalse(narrowReviewFrame.intersects(narrowDismissFrame))
        XCTAssertTrue(narrowDiffButton.isAccessibilityEnabled?() ?? false)
        XCTAssertTrue(narrowReviewButton.isAccessibilityEnabled?() ?? false)
        XCTAssertTrue(narrowDismissButton.isAccessibilityEnabled?() ?? false)
        try await capture(window, name: "thread-cleanup-narrow-layout")
    }

    func testCleanupSheetBusyRetryCancellationAndThreadSwitchClosure() async throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let project = Project(name: "RxCode", path: "/Users/example/RxCode")
        state.projects = [project]
        let windowState = WindowState()
        windowState.selectedProject = project
        let threadID = "thread-sheet-\(UUID().uuidString)"
        windowState.currentSessionId = threadID

        let users = (0..<2).map { ChatMessage(role: .user, content: "Scratch \($0)") }
        let folders = users.map { ThreadTemporaryFiles().workspace(for: $0.id) }
        defer { for folder in folders { try? FileManager.default.removeItem(at: folder) } }
        for (index, folder) in folders.enumerated() {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(repeating: 0x41, count: (index + 1) * 16_384).write(to: folder.appending(component: "output-\(index).txt"))
        }
        state.updateState(threadID) { $0.messages = users }

        let root = VStack {
            Spacer()
            ThreadComposerBanner()
        }
        .frame(width: 720, height: 480)
        .background(ClaudeTheme.background)
        .environment(state)
        .environment(windowState)
        .appThemeForeground()

        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.center()
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        var axRole: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &axRole)

        // Open sheet and capture screenshot.
        let reviewButton = try await waitForElement(identifier: "thread-cleanup-review", in: window)
        XCTAssertEqual(reviewButton.accessibilityPerformPress?(), true)
        let sheet = try await waitForAttachedSheet(in: window)
        sheet.appearance = window.appearance
        sheet.makeKey()
        let checkboxes = try await waitForCheckboxes(count: 2, in: sheet)
        XCTAssertEqual(checkboxes.count, 2)
        guard checkboxes.count == 2 else { return }
        // Check first item so the sheet screenshot shows active selection + size summary.
        XCTAssertTrue(press(checkboxes[0]))
        try await Task.sleep(for: .milliseconds(350))
        try await capture(sheet, name: "thread-cleanup-review-sheet")

        // Cancel in sheet toolbar without deleting files.
        let cancelSheetButton = try await waitForButton(exactTitle: "Cancel", in: sheet)
        XCTAssertTrue(press(cancelSheetButton))
        try await waitForNoAttachedSheet(in: window)
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        // Reopen sheet, select both items, start background work, and verify busy message + fresh confirmation on retry.
        let reopenButton = try await waitForElement(identifier: "thread-cleanup-review", in: window)
        XCTAssertTrue(press(reopenButton))
        let sheet2 = try await waitForAttachedSheet(in: window)
        sheet2.makeKey()
        let selectAll = try await waitForButton(exactTitle: "Select All", in: sheet2)
        XCTAssertTrue(press(selectAll))
        _ = try await waitForStaticText(containing: "2 selected", in: sheet2)

        // Background work starts while review is open: banner hides, sheet stays open.
        state.updateState(threadID) { $0.liveBackgroundTaskIds = ["bg-job"] }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(window.attachedSheet, "Review sheet must stay open when the thread becomes busy")

        // Confirm permanent deletion while busy -> busy message shown, selection preserved, files untouched.
        let deleteTrigger = try await waitForButton(exactTitle: "Delete Permanently…", in: sheet2)
        XCTAssertTrue(press(deleteTrigger))
        let alert1 = try await waitForAttachedSheet(in: sheet2)
        let confirmDelete1 = try await waitForButton(exactTitle: "Delete Permanently", in: alert1)
        _ = press(confirmDelete1)
        try await waitForNoAttachedSheet(in: sheet2)

        let busyBanner = try await waitForElement(identifier: "thread-cleanup-busy-message", in: sheet2)
        XCTAssertTrue(accessibilityText(of: busyBanner).contains(ThreadCleanupSheet.busyThreadMessage))
        _ = try await waitForStaticText(containing: "2 selected", in: sheet2)
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        // Finish background work -> retry requires a fresh confirmation alert.
        state.updateState(threadID) { $0.liveBackgroundTaskIds = [] }
        let deleteRetry = try await waitForButton(exactTitle: "Delete Permanently…", in: sheet2)
        XCTAssertTrue(press(deleteRetry))
        let alert2 = try await waitForAttachedSheet(in: sheet2)
        let cancelAlert = try await waitForButton(exactTitle: "Cancel", in: alert2)
        _ = press(cancelAlert)
        try await waitForNoAttachedSheet(in: sheet2)
        XCTAssertTrue(folders.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        // Confirm again after cancellation, then verify both folders disappear.
        // Reacquire the button after the native alert dismisses and the toolbar updates.
        let deleteAfterCancel = try await waitForButton(exactTitle: "Delete Permanently…", in: sheet2)
        XCTAssertTrue(press(deleteAfterCancel))
        let alert3 = try await waitForAttachedSheet(in: sheet2)
        let confirmDelete2 = try await waitForButton(exactTitle: "Delete Permanently", in: alert3)
        _ = press(confirmDelete2)
        try await waitForNoAttachedSheet(in: window)
        XCTAssertTrue(folders.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        try await waitForElementToDisappear(identifier: "thread-cleanup-review", in: window)

        // Recreate one folder, reopen sheet, and verify switching threads closes the review sheet.
        try FileManager.default.createDirectory(at: folders[0], withIntermediateDirectories: false)
        state.notifyThreadCleanupChanged(for: threadID)
        let reviewAgain = try await waitForElement(identifier: "thread-cleanup-review", in: window)
        XCTAssertTrue(press(reviewAgain))
        _ = try await waitForAttachedSheet(in: window)
        windowState.currentSessionId = "other-thread"
        try await waitForNoAttachedSheet(in: window)
    }

    // MARK: - macOS Accessibility & Screenshot Helpers

    private func press(_ element: AnyObject) -> Bool {
        if let button = element as? NSButton {
            button.performClick(nil)
            return true
        }
        if let parentButton = element.accessibilityParent?() as? NSButton {
            parentButton.performClick(nil)
            return true
        }
        return element.accessibilityPerformPress?() ?? false
    }

    private func allAccessibilityElements(in root: AnyObject) -> [AnyObject] {
        var result: [AnyObject] = []
        var visited = Set<ObjectIdentifier>()
        var stack: [AnyObject] = [root]
        while let current = stack.popLast() {
            let id = ObjectIdentifier(current)
            guard visited.insert(id).inserted else { continue }
            result.append(current)
            if let window = current as? NSWindow, let content = window.contentView {
                stack.append(content)
            }
            if let view = current as? NSView {
                stack.append(contentsOf: view.subviews)
            }
            if let children = current.accessibilityChildren?() {
                stack.append(contentsOf: children.map { $0 as AnyObject })
            }
        }
        return result
    }

    private func accessibilityText(of element: AnyObject) -> String {
        let valueSelector = NSSelectorFromString("accessibilityValue")
        var parts: [String] = []
        for node in allAccessibilityElements(in: element) {
            if let label = node.accessibilityLabel?(), !label.isEmpty { parts.append(label) }
            if let title = node.accessibilityTitle?(), !title.isEmpty { parts.append(title) }
            if let obj = node as? NSObject, obj.responds(to: valueSelector),
               let value = obj.perform(valueSelector)?.takeUnretainedValue() as? String, !value.isEmpty {
                parts.append(value)
            }
        }
        return parts.joined(separator: " ")
    }

    private func containsElement(_ root: AnyObject, targetIdentifier: String) -> Bool {
        allAccessibilityElements(in: root).dropFirst().contains {
            $0.accessibilityIdentifier?() == targetIdentifier
        }
    }

    private func waitForElement(identifier: String, in window: NSWindow) async throws -> AnyObject {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let found = allAccessibilityElements(in: window).first(where: { $0.accessibilityIdentifier?() == identifier }) {
                return found
            }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(
            allAccessibilityElements(in: window).first(where: { $0.accessibilityIdentifier?() == identifier }),
            "Missing element with identifier \(identifier)"
        )
    }

    private func waitForElementToDisappear(identifier: String, in window: NSWindow) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if !allAccessibilityElements(in: window).contains(where: { $0.accessibilityIdentifier?() == identifier }) {
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("Element \(identifier) remained visible")
    }

    private func waitForButton(exactTitle: String, in window: NSWindow) async throws -> AnyObject {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let found = allAccessibilityElements(in: window).first(where: {
                $0.accessibilityRole?() == .button && $0.isAccessibilityEnabled?() != false &&
                ($0.accessibilityTitle?() == exactTitle || $0.accessibilityLabel?() == exactTitle)
            }) {
                return found
            }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "Missing button titled \(exactTitle)")
    }

    private func waitForButton(containing substring: String, in window: NSWindow) async throws -> AnyObject {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let found = allAccessibilityElements(in: window).first(where: {
                $0.accessibilityRole?() == .button && accessibilityText(of: $0).contains(substring)
            }) {
                return found
            }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "Missing button containing \(substring)")
    }

    private func waitForStaticText(containing substring: String, in window: NSWindow) async throws -> AnyObject {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let found = allAccessibilityElements(in: window).first(where: {
                $0.accessibilityRole?() == .staticText && accessibilityText(of: $0).contains(substring)
            }) {
                return found
            }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "Missing static text containing \(substring)")
    }

    private func waitForCheckboxes(count: Int, in window: NSWindow) async throws -> [AnyObject] {
        func distinctCheckboxes() -> [AnyObject] {
            var seenLabels = Set<String>()
            var result: [AnyObject] = []
            for element in allAccessibilityElements(in: window) where element.accessibilityRole?() == .checkBox {
                let key = element.accessibilityLabel?() ?? "\(element.accessibilityFrame?() ?? .zero)"
                if seenLabels.insert(key).inserted {
                    result.append(element)
                }
            }
            return result
        }
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            let found = distinctCheckboxes()
            if found.count >= count { return Array(found.prefix(count)) }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return distinctCheckboxes()
    }

    private func waitForAttachedSheet(in window: NSWindow) async throws -> NSWindow {
        let deadline = ContinuousClock.now + .seconds(5)
        while window.attachedSheet == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        return try XCTUnwrap(window.attachedSheet, "Expected attached sheet")
    }

    private func waitForNoAttachedSheet(
        in window: NSWindow, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while window.attachedSheet != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(window.attachedSheet, "Expected attached sheet to dismiss", file: file, line: line)
    }

    private func capture(_ window: NSWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(350))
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
        if let dir = ProcessInfo.processInfo.environment["RXCODE_CLEANUP_SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(filePath: dir).appending(component: "\(name).png")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
        }
    }
}
