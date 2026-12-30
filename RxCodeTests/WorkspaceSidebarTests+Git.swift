import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import ViewInspector
import XCTest
@testable import RxCode

extension WorkspaceSidebarTests {
    func testGitWindowPollsRemoteBranchesAndShowsTheDeleteOption() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ arguments: String...) async throws {
            if let error = await GitHelper.runWithError(arguments, at: repo.path) {
                XCTFail(error)
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try await git("init", "-b", "publisher")
        for message in ["First", "Second"] {
            try await git("-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                          "commit", "--allow-empty", "-m", message)
        }
        try await git("init", "--bare", "-b", "main", ".git/server")
        try await git("remote", "add", "origin", repo.appending(path: ".git/server").path)
        try await git("push", "origin", "HEAD:refs/heads/publisher", "HEAD^:refs/heads/main")
        try await git("branch", "--track", "review", "origin/main")
        let store = GitWorkflowStore(root: repo.path)
        await store.reload()
        let review = try XCTUnwrap(store.snapshot.localBranches.first { $0.name == "review" })
        store.presentDeleteBranches([review])
        guard case .deleteBranches(let branches, let remotes) = store.sheet else {
            return XCTFail("Expected the branch deletion sheet")
        }
        let sheet = GitDeleteBranchesSheet(runService: RunService(), store: store, branches: branches, remotes: remotes)
        let toggle = try sheet.inspect().find(ViewType.Toggle.self)
        XCTAssertTrue(try toggle.isOn())
        XCTAssertEqual(try toggle.labelView().find(ViewType.Text.self).string(), "Also delete “origin/main” from the remote")
        store.sheet = nil

        try await git("-C", ".git/server", "update-ref", "refs/heads/main", "refs/heads/publisher")
        let polling = Task { await store.fetchRemotesPeriodically(every: .milliseconds(40)) }
        defer { polling.cancel() }
        func waitForCount(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while store.snapshot.localBranches.first(where: { $0.name == "review" })?.behind != count {
                guard ContinuousClock.now < deadline else { return XCTFail("Expected \(count) incoming commits") }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        try await waitForCount(1)
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            GitWorkflowSidebar(store: store).frame(width: 240)
            Divider()
            GitHistoryGraphView(store: store)
        }.background(Color(nsColor: .windowBackgroundColor)).environment(RepositoryStatus()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(tableView(in: host))
        for row in 0..<table.numberOfRows {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            await Task.yield()
            if store.selection == .branch("review") { break }
        }
        XCTAssertEqual(store.selection, .branch("review"))
        XCTAssertEqual(store.snapshot.currentBranch, "publisher")
        await store.reloadHistory()
        XCTAssertEqual(store.commits.map(\.subject), ["Second", "First"])
        XCTAssertEqual(store.highlightedCommits, [review.tip])
        XCTAssertEqual(store.selectedCommitID, review.tip)
        let rowBounds = table.rect(ofRow: table.selectedRow)
        let point = table.convert(CGPoint(x: rowBounds.midX, y: rowBounds.midY), to: nil)
        // Let AppKit dispatch the full double-click to the SwiftUI list.
        for click in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: click, pressure: type == .leftMouseDown ? 1 : 0))
                NSApp.postEvent(event, atStart: false)
            }
        }
        let checkoutDeadline = ContinuousClock.now + .seconds(5)
        while store.snapshot.currentBranch != "review", ContinuousClock.now < checkoutDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(store.snapshot.currentBranch, "review")
        try await git("-C", ".git/server", "update-ref", "refs/heads/main", "refs/heads/publisher^")
        try await waitForCount(0)
        polling.cancel()
        await polling.value
        try await git("-C", ".git/server", "update-ref", "-d", "refs/heads/main")
        let fetchFailure = await store.fetchRemotes()
        XCTAssertNil(fetchFailure)
        await store.reload()
        let retained = try XCTUnwrap(store.currentBranch)
        XCTAssertEqual(retained.name, "review")
        var warnedBranch: GitLocalBranch?
        let row = GitBranchRow(branch: retained, onShowUpstreamWarning: { warnedBranch = $0 })
        let warning = try row.inspect().find(ViewType.Button.self)
        XCTAssertEqual(try warning.labelView().image().actualImage().name(), "exclamationmark.triangle.fill")
        try warning.tap()
        XCTAssertEqual(warnedBranch?.upstream, "origin/main")
        let healthyRow = GitBranchRow(branch: review, onShowUpstreamWarning: { _ in })
        XCTAssertThrowsError(try healthyRow.inspect().find(ViewType.Button.self))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(bitmap)
        let attachment = XCTAttachment(image: image)
        attachment.name = "Selected branch history and deleted upstream"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertNil(store.operation)
        XCTAssertNil(store.failure)
    }

    func testGitSidebarSectionContextMenusCreateBranchAndTag() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ arguments: String...) async throws {
            if let error = await GitHelper.runWithError(arguments, at: repo.path) {
                XCTFail(error)
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try await git("init", "-b", "main")
        try await git("-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                      "commit", "--allow-empty", "-m", "Initial commit")

        let store = GitWorkflowStore(root: repo.path)
        await store.reload()
        XCTAssertTrue(store.snapshot.tags.isEmpty)
        let head = try XCTUnwrap(store.snapshot.headCommit)

        let host = NSHostingView(rootView: GitWorkflowSidebar(store: store).environment(RepositoryStatus()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 310, height: 550),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()

        let table = try XCTUnwrap(tableView(in: host))
        let menus = try (0..<table.numberOfRows).compactMap { try resolvedMenu(at: $0, in: table, host: host) }

        let branchesMenu = try XCTUnwrap(menus.first { $0.items.contains { $0.title == "New Branch…" } })
        let newBranchIndex = try XCTUnwrap(branchesMenu.items.firstIndex { $0.title == "New Branch…" })
        XCTAssertTrue(branchesMenu.items[newBranchIndex].isEnabled)
        branchesMenu.performActionForItem(at: newBranchIndex)
        if case .createBranch(let startPoint, let label) = store.sheet {
            XCTAssertEqual(startPoint, "HEAD")
            XCTAssertEqual(label, "main")
        } else {
            XCTFail("Expected createBranch sheet, got \(String(describing: store.sheet))")
        }

        store.sheet = nil

        let tagsMenu = try XCTUnwrap(menus.first { $0.items.contains { $0.title == "New Tag…" } })
        let newTagIndex = try XCTUnwrap(tagsMenu.items.firstIndex { $0.title == "New Tag…" })
        XCTAssertTrue(tagsMenu.items[newTagIndex].isEnabled)
        tagsMenu.performActionForItem(at: newTagIndex)
        if case .createTag(let target, let label) = store.sheet {
            XCTAssertEqual(target, head)
            XCTAssertTrue(label.contains("Initial commit"))
        } else {
            XCTFail("Expected createTag sheet, got \(String(describing: store.sheet))")
        }
    }

    func testBranchFocusAndMultiSelectionDelete() async throws {
        let repo = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ arguments: String...) async throws {
            if let error = await GitHelper.runWithError(arguments, at: repo.path) {
                XCTFail(error)
                throw CocoaError(.fileWriteUnknown)
            }
        }
        func commit(_ subject: String) async throws {
            try await git("-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                          "commit", "--allow-empty", "-m", subject)
        }
        try await git("init", "-b", "main")
        try await commit("Base")
        try await git("switch", "-c", "topic")
        try await commit("Topic")
        try await git("switch", "main")
        try await commit("Main")
        try await git("branch", "scratch")
        try await git("init", "--bare", "-b", "main", ".git/server")
        try await git("remote", "add", "origin", repo.appending(path: ".git/server").path)
        try await git("push", "-u", "origin", "topic:refs/heads/published")
        try await git("push", "origin", "HEAD^:refs/heads/server-only")
        let store = GitWorkflowStore(root: repo.path)
        await store.reload()
        let all = store.commits
        let topic = try XCTUnwrap(all.first { $0.subject == "Topic" })
        let base = try XCTUnwrap(all.first { $0.subject == "Base" })
        let main = try XCTUnwrap(all.first { $0.subject == "Main" })
        for item in [GitSidebarItem.branch("topic"), .remoteBranch("origin/published")] {
            store.selection = item
            await store.reloadHistory()
            XCTAssertEqual(store.commits, all)
            XCTAssertEqual(store.selectedCommitID, topic.id)
            store.selectedCommitID = main.id
            XCTAssertEqual(store.highlightedCommits, [base.id, topic.id])
            XCTAssertFalse(store.isOnCurrentBranch(topic))
        }
        store.selection = .allCommits
        store.checkout(.remoteBranch("origin/server-only"))
        let checkoutDeadline = ContinuousClock.now + .seconds(5)
        while store.operation != nil, ContinuousClock.now < checkoutDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(store.selection, .branch("server-only"))
        XCTAssertEqual(store.snapshot.currentBranch, "server-only")
        XCTAssertEqual(store.selectedCommitID, base.id)
        XCTAssertEqual(store.highlightedCommits, [base.id])
        XCTAssertEqual(Set(store.commits.map(\.id)), Set(all.map(\.id)))

        let host = NSHostingView(rootView: GitWorkflowSidebar(store: store).environment(RepositoryStatus()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 310, height: 550),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(tableView(in: host))
        let items: Set<GitSidebarItem> = [.branch("topic"), .branch("scratch")]
        var indices = IndexSet()
        for index in 0..<table.numberOfRows {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            await Task.yield()
            if items.contains(store.selection) { indices.insert(index) }
            if indices.count == items.count { break }
        }
        XCTAssertEqual(indices.count, 2)
        table.selectRowIndexes(indices, byExtendingSelection: false)
        await Task.yield()
        XCTAssertEqual(store.sidebarSelection, items)
        let menu = try XCTUnwrap(resolvedMenu(at: XCTUnwrap(indices.last), in: table, host: host))
        let delete = try XCTUnwrap(menu.items.firstIndex { $0.title == "Delete 2 Branches…" })
        menu.performActionForItem(at: delete)
        guard case .deleteBranches(let branches, let remotes) = store.sheet else {
            return XCTFail("Expected a batch deletion sheet")
        }
        XCTAssertEqual(Set(branches.map(\.name)), ["topic", "scratch"])
        XCTAssertEqual(remotes.map(\.refName), ["origin/published"])
        let sheet = GitDeleteBranchesSheet(runService: RunService(), store: store, branches: branches, remotes: remotes)
        ViewHosting.host(view: sheet)
        defer { ViewHosting.expel() }
        let toggle = try sheet.inspect().find(ViewType.Toggle.self)
        XCTAssertTrue(try toggle.isOn())
        try sheet.inspect().find(ViewType.Form.self).toolbar().find(button: "Delete").tap()
        let deadline = ContinuousClock.now + .seconds(10)
        while store.snapshot.localBranches.count > 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(store.snapshot.localBranches.map(\.name), ["main", "server-only"])
        XCTAssertEqual(store.selection, .allCommits)
        XCTAssertNil(store.highlightedCommits)
        let server = await GitRepositoryLoader.branches(at: repo.appending(path: ".git/server").path)
        XCTAssertEqual(server.local.map(\.name), ["server-only"])
    }

    private func tableView(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.tableView(in: $0) }.first
    }

    private func resolvedMenu(at row: Int, in table: NSTableView, host: NSView) throws -> NSMenu? {
        let bounds = table.rect(ofRow: row)
        guard bounds.height > 0, let window = host.window else { return nil }
        let point = table.convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var candidate = host.hitTest(host.convert(point, from: nil))
        while let view = candidate {
            if let menu = view.menu(for: event) {
                menu.delegate?.menuNeedsUpdate?(menu)
                if !menu.items.isEmpty { return menu }
            }
            candidate = view.superview
        }
        return nil
    }
}
