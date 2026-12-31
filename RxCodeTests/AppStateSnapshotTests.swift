import SwiftUI
import ScreenCaptureKit
import Observation
import os
import XCTest
import RxCodeCore
import RxCodeSync
@testable import RxCode

@MainActor
final class AppStateSnapshotTests: XCTestCase {
    private var persistence: MockAppStatePersistence!
    private var appState: AppState!
    private var window: WindowState!

    override func setUp() async throws {
        persistence = MockAppStatePersistence()
        appState = AppState(persistence: persistence, startBackgroundServices: false)
        window = WindowState()
    }

    override func tearDown() async throws {
        window = nil
        appState = nil
        persistence = nil
    }

    func testReadingRegisteredWindowsDoesNotInvalidateExtensionDetails() {
        appState.registerLiveWindow(window)
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            XCTAssertTrue(appState.registeredWindows().first === window)
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        XCTAssertTrue(appState.registeredWindows().first === window)
        XCTAssertEqual(invalidations.withLock { $0 }, 0)

        let other = WindowState()
        appState.registerLiveWindow(other)
        XCTAssertEqual(invalidations.withLock { $0 }, 1)
        window = nil
        XCTAssertEqual(appState.registeredWindows().count, 1)
        XCTAssertTrue(appState.registeredWindows().first === other)
    }

    func testComputerUseCaptureLimitsTheLongestEdgeWithoutUpscaling() {
        let configuration = SCStreamConfiguration()
        let rect = CGRect(x: 0, y: 0, width: 600, height: 1200)
        ComputerUseWindowCapture.apply(contentRect: rect, pixelScale: 2, to: configuration)
        XCTAssertEqual(configuration.width, 320)
        XCTAssertEqual(configuration.height, 640)
        ComputerUseWindowCapture.apply(contentRect: rect, pixelScale: 2, maxDimension: 1920, to: configuration)
        XCTAssertEqual(configuration.width, 960)
        XCTAssertEqual(configuration.height, 1920)
        ComputerUseWindowCapture.apply(contentRect: rect, pixelScale: 2, maxDimension: 3840, to: configuration)
        XCTAssertEqual(configuration.width, 1200)
        XCTAssertEqual(configuration.height, 2400)
    }

    func testComputerUseDenialPausesEveryPreviewUntilExplicitGrant() async {
        var lookups = 0
        let access = ComputerUsePreviewAccess(preflight: { true }) {
            lookups += 1
            if lookups == 1 {
                throw NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
            }
            return []
        }
        let target = ComputerUseNativeWindowTarget(appID: "test", windowTitle: nil)
        let preview = ComputerUseLiveWindowStream(target: target, access: access)
        let viewer = ComputerUseLiveWindowStream(target: target, access: access)
        let concurrent = Task { await viewer.refresh() }
        await preview.refresh()
        await concurrent.value
        XCTAssertEqual(preview.status, .needsAccess)
        XCTAssertEqual(viewer.status, .needsAccess)
        await preview.refresh()
        let reopened = ComputerUseLiveWindowStream(target: target, access: access)
        await reopened.refresh()
        access.didRequestAccess(granted: false)
        await reopened.refresh()
        XCTAssertEqual(reopened.status, .needsAccess)
        XCTAssertEqual(lookups, 1)

        access.didRequestAccess(granted: true)
        await reopened.refresh()
        XCTAssertEqual(reopened.status, .searching)
        XCTAssertEqual(lookups, 2)
    }

    func testComputerUsePreviewRetriesTransientErrorsButHonorsStop() async {
        var lookups = 0
        let access = ComputerUsePreviewAccess(preflight: { true }) {
            lookups += 1
            if lookups == 1 {
                throw NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.failedToStart.rawValue)
            }
            return []
        }
        let preview = ComputerUseLiveWindowStream(target: .init(appID: "test", windowTitle: nil), access: access)
        await preview.refresh()
        await preview.refresh()
        XCTAssertEqual(preview.status, .searching)
        access.pauseIfDenied(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
        await preview.refresh()
        XCTAssertEqual(preview.status, .needsAccess)
        XCTAssertEqual(lookups, 2)
    }

    func testComputerUsePreviewKeepsSnapshotWithoutPermission() async throws {
        let access = ComputerUsePreviewAccess(preflight: { false }) {
            XCTFail("A failed preflight must skip window discovery")
            return []
        }
        let preview = ComputerUseLiveWindowStream(target: .init(appID: "test", windowTitle: nil), access: access)
        await preview.refresh()
        let fixture = ImageRenderer(content: Label("Build succeeded", systemImage: "checkmark.circle.fill")
            .font(.title).foregroundStyle(.green).frame(width: 640, height: 400).background(.black))
        let snapshot = try XCTUnwrap(fixture.cgImage)
        let item = ComputerUsePreviewItem(window: .init(id: .native(appID: "test"), title: "Build", preview: snapshot),
                                          stream: preview)
        XCTAssertTrue(item.needsAccess)
        XCTAssertFalse(item.isLive)
        XCTAssertTrue(item.frame === snapshot)
        let view = NSHostingView(rootView: ComputerUsePreviewSurface(item: item, onChooseWindow: {})
            .frame(width: 340, height: 212)
            .overlay(alignment: .topTrailing) { ComputerUseLiveIndicator(item: item).padding(8) })
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 212),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        host.contentView = view
        host.orderBack(nil)
        defer { host.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "Paused window preview"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testComputerUseStreamSendsOnlyTheSelectedPreviewAndEndsWithTurn() async throws {
        @MainActor final class Transport: ScreenShareTransport {
            var states: [ScreenShareStatePayload] = []
            var frames: [ScreenFramePayload] = []
            var window: ComputerUseMonitorWindow?
            func isPairedPeer(_ pubkeyHex: String) -> Bool { pubkeyHex == "phone" }
            func send(_ payload: RxCodeSync.Payload, toHex hex: String) async {
                XCTAssertEqual(hex, "phone")
                switch payload {
                case .screenShareState(let value): states.append(value)
                case .screenFrame(let frame): frames.append(frame)
                default: XCTFail("Unexpected payload")
                }
            }
        }
        let phone = Transport()
        let service = ScreenShareService(transport: phone)
        defer { service.stop() }
        let turn = UUID()
        let start = ScreenShareRequestPayload(action: .startComputerUse, computerUseStreamID: turn,
                                              maxDimension: 1280, framesPerSecond: 4, viewerID: UUID())
        let source: ScreenShareService.WindowSource = { $0 == turn ? phone.window : nil }
        let image = try XCTUnwrap(ImageRenderer(content: Color.blue.frame(width: 2000, height: 1000)).cgImage)
        let data = try XCTUnwrap(ComputerControl.encodeJPEG(image, quality: 0.8))
        phone.window = ComputerUseMonitorWindow.observed(inResult: .object([
            "_meta": .object(["codex/toolSurface": .object([
                "kind": .string("browserUse"), "browserId": .string("test"),
                "screenshot": .object([
                    "tabId": .string("1"), "url": .string("data:image/jpeg;base64,\(data.base64EncodedString())")
                ])
            ])])
        ])).first
        XCTAssertEqual(phone.window?.preview?.width, 640)
        await service.handle(start, from: "phone", window: source)
        XCTAssertEqual(phone.states.last?.status, .denied)
        service.apply(.init(allowsViewing: true, allowsControl: true))
        await service.handle(start, from: "phone", window: source)
        for _ in 0..<50 where phone.frames.isEmpty { try await Task.sleep(for: .milliseconds(30)) }
        let frame = try XCTUnwrap(phone.frames.first)
        XCTAssertEqual(frame.width, 1280)
        XCTAssertEqual(frame.height, 640)
        XCTAssertEqual(NSBitmapImageRep(data: frame.jpeg)?.pixelsWide, 1280)
        XCTAssertEqual(phone.states.last?.captureMaxDimension, 1280)
        XCTAssertEqual(phone.states.last?.targetFramesPerSecond, 4)
        service.acknowledge(.init(sessionID: frame.sessionID, seq: frame.seq), from: "phone")
        await service.handle(.init(action: .setResolution, sessionID: frame.sessionID,
                                   maxDimension: 2560, framesPerSecond: 30), from: "phone", window: source)
        for _ in 0..<50 where phone.frames.count < 2 { try await Task.sleep(for: .milliseconds(30)) }
        let updated = try XCTUnwrap(phone.frames.last)
        XCTAssertEqual(updated.sessionID, frame.sessionID)
        XCTAssertEqual(updated.width, 2000)
        XCTAssertEqual(updated.height, 1000)
        XCTAssertEqual(NSBitmapImageRep(data: updated.jpeg)?.pixelsWide, 2000)
        XCTAssertEqual(phone.states.last?.captureMaxDimension, 2560)
        XCTAssertEqual(phone.states.last?.targetFramesPerSecond, 30)
        await service.handle(.init(action: .selectDisplay, sessionID: frame.sessionID, displayID: 1), from: "phone", window: source)
        await service.handle(.init(action: .requestControl, sessionID: frame.sessionID), from: "phone", window: source)
        await service.handle(.init(action: .wakeScreen, sessionID: frame.sessionID), from: "phone", window: source)
        await service.handle(start, from: "phone", window: source)
        await Task.yield()
        XCTAssertEqual(phone.states.last?.sessionID, frame.sessionID)
        XCTAssertTrue(phone.states.allSatisfy { !$0.controlGranted && $0.displays.isEmpty && $0.activeDisplayID == nil })
        XCTAssertTrue(phone.states.allSatisfy { $0.canWakeScreen != true })
        phone.window = nil
        for _ in 0..<50 where phone.states.last?.status != .stopped { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(phone.states.last?.status, .stopped)
    }

    func testFloatingMonitorAppearsAndMinimizes() async throws {
        let key = "codex-preview"
        var state = streamState(isStreaming: true)
        let fixture = ImageRenderer(content: Label("Build succeeded", systemImage: "checkmark.circle.fill")
            .font(.title).foregroundStyle(.green).frame(width: 640, height: 400).background(.black))
        state.computerUseWindows = [ComputerUseMonitorWindow(
            id: .browser(browserID: "test", tabID: "build"), title: "build.example.com",
            preview: try XCTUnwrap(fixture.cgImage)
        )]
        appState.sessionStates[key] = state
        let view = NSHostingView(rootView: ComputerUseMonitorOverlay(sessionKey: key)
            .environment(appState).environment(window).frame(width: 380, height: 300)
            .background(Color(nsColor: .windowBackgroundColor)))
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 300),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        host.contentView = view
        host.orderBack(nil)
        defer { host.orderOut(nil) }
        func capture() async throws -> Data {
            try await Task.sleep(for: .milliseconds(350))
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let expanded = try await capture()
        let attachment = XCTAttachment(data: expanded, uniformTypeIdentifier: "public.png")
        attachment.name = "Floating Codex monitor"
        attachment.lifetime = .keepAlways
        add(attachment)
        window.isComputerUsePreviewMinimized = true
        let collapsed = try await capture()
        XCTAssertGreaterThan(expanded.count, collapsed.count)
        appState.sessionStates[key]?.isStreaming = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(window.isComputerUsePreviewMinimized)
    }

    func testMobileThreadPagesCoverOpenAndArchivedHistory() async throws {
        let project = makeProject("Paged")
        let other = makeProject("Other")
        appState.projects = [project, other]
        appState.allSessionSummaries = (0..<100).map { index in
            var summary = ChatSession(id: "thread-\(index)", projectId: index == 99 ? other.id : project.id).summary
            summary.updatedAt = Date(timeIntervalSince1970: Double(index))
            summary.isArchived = index < 40
            return summary
        }
        let snapshot = SnapshotPayload(projects: appState.projects, sessions: await appState.mobileSessionSummaries()).pagingThreads()
        XCTAssertEqual(snapshot.sessions.count, ThreadPaging.pageSize + 1)
        let info = try XCTUnwrap(snapshot.threadPages?.first { $0.projectId == project.id })
        XCTAssertEqual(info.threadCount, 59)
        XCTAssertEqual(info.archivedCount, 40)

        // Same path a phone request takes, including decoding and encoding.
        func pages(archived: Bool, after start: ThreadPageCursor?) async throws -> [String] {
            var cursor = start
            var ids: [String] = []
            for _ in 0..<10 {
                let body = try JSONEncoder().encode(ThreadPageRequest(
                    projectId: project.id, archived: archived, after: cursor, limit: 12
                ))
                let data = try await appState.performAutopilotOperation(.threadPage, request: AutopilotRequestPayload(
                    domain: .project, operation: .threadPage, body: body
                ))
                let page = try JSONDecoder().decode(ThreadPageResult.self, from: XCTUnwrap(data))
                ids += page.sessions.map(\.id)
                cursor = page.cursor
                if page.remainingCount == 0 { break }
            }
            return ids
        }
        let open = try await pages(archived: false, after: info.cursor)
        XCTAssertEqual(open, (40..<69).reversed().map { "thread-\($0)" })
        let archived = try await pages(archived: true, after: nil)
        XCTAssertEqual(archived, (0..<40).reversed().map { "thread-\($0)" })
    }

    func testMobileComputerUseFollowsTheActiveTurnOnly() throws {
        let project = makeProject("Preview")
        let session = ChatSession(id: UUID().uuidString, projectId: project.id)
        appState.projects = [project]
        appState.allSessionSummaries = [session.summary]
        let stream = UUID()
        var state = streamState(isStreaming: true)
        state.activeStreamId = stream
        appState.sessionStates[session.id] = state
        XCTAssertNil(appState.mobileSessionSummary(for: session.id)?.computerUseStreamID)
        let old = ComputerUseMonitorWindow(id: .native(appID: "a"), title: "Old", observedAt: .distantPast)
        let new = ComputerUseMonitorWindow(id: .native(appID: "b"), title: "New")
        state.computerUseWindows = [old, new]
        appState.sessionStates[session.id] = state
        let summary = try XCTUnwrap(appState.mobileSessionSummary(for: session.id))
        XCTAssertEqual(summary.computerUseStreamID, stream)
        XCTAssertEqual(appState.computerUseWindow(for: stream), new)
        XCTAssertNil(appState.computerUseWindow(for: UUID()))
        appState.sessionStates[session.id]?.isStreaming = false
        XCTAssertNil(appState.computerUseWindow(for: stream))
        XCTAssertNil(appState.mobileSessionSummary(for: session.id)?.computerUseStreamID)
    }

    func testPreviewObservesWindowChangesIndependentlyOfStreamTraffic() {
        let session = "preview"
        appState.sessionStates[session] = streamState(isStreaming: true)
        let firstWindow = ComputerUseMonitorWindow(id: .native(appID: "test"), title: "First")
        let appeared = expectation(description: "Window appeared")
        withObservationTracking {
            XCTAssertTrue(appState.computerUseMonitors(forSession: session).isEmpty)
        } onChange: {
            appeared.fulfill()
        }
        appState.sessionStates[session]?.computerUseWindows = [firstWindow]
        XCTAssertEqual(XCTWaiter.wait(for: [appeared], timeout: 0), .completed)

        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            XCTAssertEqual(appState.computerUseMonitors(forSession: session), [firstWindow])
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        for index in 0..<500 {
            appState.sessionStates[session]?.textDeltaBuffer = String(index)
        }
        // An unrelated write must leave the one-shot observation armed.
        XCTAssertEqual(invalidations.withLock { $0 }, 0)
        let secondWindow = ComputerUseMonitorWindow(id: firstWindow.id, title: "Second")
        appState.sessionStates[session]?.computerUseWindows = [secondWindow]
        XCTAssertEqual(invalidations.withLock { $0 }, 1)
        XCTAssertEqual(appState.computerUseMonitors(forSession: session), [secondWindow])
    }

    func testPreviewFollowsSessionReplacementAndCompletion() {
        let preview = ComputerUseMonitorWindow(id: .native(appID: "test"), title: "Window")
        var state = streamState(isStreaming: true)
        state.computerUseWindows = [preview]
        appState.sessionStates["pending"] = state
        appState.sessionStates = ["resolved": state]
        XCTAssertTrue(appState.computerUseMonitors(forSession: "pending").isEmpty)
        XCTAssertEqual(appState.computerUseMonitors(forSession: "resolved"), [preview])
        appState.sessionStates["resolved"]?.isStreaming = false
        XCTAssertTrue(appState.computerUseMonitors(forSession: "resolved").isEmpty)
    }

    func testProjectAttentionRefreshesAfterSessionRedirectAndRemoval() {
        let project = makeProject("Attention")
        let otherProject = makeProject("Other Project")
        let previousID = "previous-attention-session"
        let currentID = "current-attention-session"
        let summary = ChatSession(id: previousID, projectId: project.id).summary
        let otherSummary = ChatSession(id: "other-attention-session", projectId: otherProject.id).summary
        appState.allSessionSummaries = [summary, otherSummary]
        appState.sessionStates = [
            currentID: streamState(isStreaming: true),
            otherSummary.id: streamState(isStreaming: true),
        ]

        XCTAssertEqual(appState.projectAttention(projectId: project.id, in: window).runningThreads, 0)
        appState.sessionIdRedirect[previousID] = currentID
        XCTAssertEqual(appState.projectAttention(projectId: project.id, in: window).runningThreads, 1)
        appState.allSessionSummaries = [otherSummary]
        XCTAssertEqual(appState.projectAttention(projectId: project.id, in: window).runningThreads, 0)
        XCTAssertEqual(appState.projectAttention(projectId: otherProject.id, in: window).runningThreads, 1)
    }

    func testCachedTaskLinksFollowBoardOrderEditsRedirectsAndRemoval() {
        let project = UUID()
        var source = ProjectTask(projectId: project, title: "Source", sourceSessionKey: "shared")
        let run = ProjectTask(projectId: project, title: "Run", sessionKey: "pending-run")
        appState.taskBoards[project] = TaskBoard(tasks: [source, run])
        XCTAssertEqual(appState.linkedTask(forSessionId: "shared", projectId: project)?.id, source.id)

        appState.sessionIdRedirect["pending-run"] = "shared"
        XCTAssertEqual(appState.linkedTask(forSessionId: "pending-run", projectId: project)?.id, source.id)
        appState.taskBoards[project]?.tasks.swapAt(0, 1)
        XCTAssertEqual(appState.linkedTask(forSessionId: "shared", projectId: project)?.id, run.id)
        source.title = "Updated source"
        appState.taskBoards[project]?.tasks = [source]
        XCTAssertEqual(appState.linkedTask(forSessionId: "shared", projectId: project)?.title, source.title)
        appState.taskBoards[project] = nil
        XCTAssertNil(appState.linkedTask(forSessionId: "shared", projectId: project))
    }

    func testBackgroundTodoRefreshTracksReplacementsAndRemovals() async {
        let todo = MessageBlock.toolCall(ToolCall(id: "todo", name: "TodoWrite", input: [
            "todos": .array([.object(["content": .string("Build"), "status": .string("pending")])]),
        ]))
        var state = SessionStreamState()
        state.messages = [ChatMessage(role: .assistant, blocks: [todo])]
        appState.sessionStates["kept"] = state
        appState.sessionStates["removed"] = state
        appState.sessionStates["removed"] = nil
        await appState.sessionActivityTodoRefreshTask?.value
        XCTAssertEqual(appState.liveTodos(forSessionId: "kept")?.items.map(\.content), ["Build"])
        XCTAssertNil(appState.sessionActivity["removed"])

        appState.sessionStates["kept"]?.messages = []
        await appState.sessionActivityTodoRefreshTask?.value
        XCTAssertNil(appState.liveTodos(forSessionId: "kept"))
    }

    func testMobileSummariesUseTheNewestTodoListIncludingClears() async throws {
        let project = makeProject("Todo Sync")
        let session = ChatSession(id: UUID().uuidString, projectId: project.id)
        appState.projects = [project]
        appState.allSessionSummaries = [session.summary]

        appState.threadStore.upsertTodoSnapshot(sessionId: session.id, items: [])
        defer { appState.threadStore.deleteTodoSnapshot(sessionId: session.id) }
        let updatedAt = try XCTUnwrap(appState.threadStore.fetchTodoSnapshot(sessionId: session.id)?.updatedAt)
        let todo = MessageBlock.toolCall(ToolCall(id: "todos", name: "TodoWrite", input: [
            "todos": .array([.object(["content": .string("Verify build"), "status": .string("in_progress")])]),
        ]))
        var state = SessionStreamState()
        state.messages = [ChatMessage(role: .assistant, blocks: [todo], timestamp: updatedAt.addingTimeInterval(-1))]
        appState.sessionStates[session.id] = state

        XCTAssertEqual(appState.mobileSessionSummary(for: session.id)?.todos, [])
        let afterClear = await appState.mobileSessionSummaries()
        XCTAssertEqual(afterClear.first?.todos, [])

        state.messages = [ChatMessage(role: .assistant, blocks: [todo], timestamp: updatedAt.addingTimeInterval(1))]
        appState.sessionStates[session.id] = state

        XCTAssertEqual(appState.mobileSessionSummary(for: session.id)?.todos?.map(\.content), ["Verify build"])
        let afterUpdate = await appState.mobileSessionSummaries()
        XCTAssertEqual(afterUpdate.first?.todos?.map(\.content), ["Verify build"])
    }

    func testMobileSnapshotLoadsSavedAgentConversationsAndSubagentHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        appState.persistence = PersistenceService(metaStore: appState.metaStore, cliStore: appState.cliStore, baseURL: root)
        let agent = AgentProfile(name: "Mobile history")
        appState.agentProfiles = [agent]
        let messages = (0...AppState.mobileMessagePageSize).map { ChatMessage(role: .user, content: "Message \($0)") }
        let conversation = ChatSession(id: "conversation", projectId: agent.id, messages: messages, origin: .codexAppServer)
        let subagent = ChatSession(id: "subagent", projectId: agent.subagentProjectId,
                                   messages: [ChatMessage(role: .assistant, content: "Job finished")], origin: .acpAgent)
        appState.allSessionSummaries = [conversation.summary, subagent.summary]
        // A thread can have runtime metadata before its transcript has been opened on the Mac.
        appState.sessionStates[subagent.id] = SessionStreamState()
        for session in [conversation, subagent] {
            try await appState.persistence.saveSession(session)
            let page = await appState.mobileActiveSessionPayload(for: session.id)
            XCTAssertEqual(page.id, session.id)
            XCTAssertEqual(page.messages?.map(\.id), session.messages.suffix(AppState.mobileMessagePageSize).map(\.id))
            XCTAssertEqual(page.hasMore, session.messages.count > AppState.mobileMessagePageSize)
        }
    }

    func testOverlappingBranchSweepsShareTheNextReadAndSeeNewBranches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("branch-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitHelper.readOutput(["init", "-q", "-b", "main"], at: root.path)
        appState.projects = (0..<6).map { Project(name: "P\($0)", path: root.path) }

        let first = Task { await appState.mobileProjectBranches() }
        while appState.mobileBranchSweep == nil || appState.queuedMobileBranchSweep != nil { await Task.yield() }
        // The first sweep has started, so later callers must not reuse its result.
        let firstSweep = appState.mobileBranchSweep
        _ = try await GitHelper.readOutput(["symbolic-ref", "HEAD", "refs/heads/feature"], at: root.path)
        let second = Task { await appState.mobileProjectBranches() }
        let third = Task { await appState.mobileProjectBranches() }
        let secondResult = await second.value
        let thirdResult = await third.value

        let firstResult = await first.value
        XCTAssertEqual(firstResult.count, 6)
        XCTAssertEqual(Set(secondResult.map(\.currentBranch)), ["feature"])
        XCTAssertEqual(secondResult.count, 6)
        XCTAssertEqual(Set(thirdResult.map(\.currentBranch)), ["feature"])
        XCTAssertNotEqual(firstSweep, appState.mobileBranchSweep)
        XCTAssertNil(appState.queuedMobileBranchSweep)
    }

    func testSnapshotBroadcastRequestsDoNotRestartARunningBroadcast() async throws {
        appState.scheduleMobileSnapshotBroadcast()
        let task = try XCTUnwrap(appState.mobileSnapshotBroadcastTask)
        appState.scheduleMobileSnapshotBroadcast()
        XCTAssertEqual(appState.mobileSnapshotBroadcastTask, task)
        XCTAssertFalse(task.isCancelled)
        await task.value
        XCTAssertNil(appState.mobileSnapshotBroadcastTask)
        XCTAssertFalse(appState.mobileSnapshotBroadcastPending)
    }

    func testMobileSnapshotDistinguishesMissingHistoryFromAnEmptyThreadAndABroadcast() async {
        let project = makeProject("History")
        let missing = ChatSession(id: "missing", projectId: project.id)
        let empty = ChatSession(id: "empty", projectId: project.id)
        let placeholder = ChatSession(id: "pending-mobile-\(UUID().uuidString)", projectId: project.id)
        appState.projects = [project]
        appState.allSessionSummaries = [missing.summary, empty.summary, placeholder.summary]
        await persistence.stubFullSession(empty)

        let unavailable = await appState.mobileActiveSessionPayload(for: missing.id)
        XCTAssertEqual(unavailable.id, missing.id)
        XCTAssertNil(unavailable.messages)
        let loaded = await appState.mobileActiveSessionPayload(for: empty.id)
        XCTAssertEqual(loaded.id, empty.id)
        XCTAssertEqual(loaded.messages, [])
        let pending = await appState.mobileActiveSessionPayload(for: placeholder.id)
        XCTAssertEqual(pending.messages, [])
        let broadcast = await appState.mobileActiveSessionPayload(for: nil)
        XCTAssertNil(broadcast.id)
        XCTAssertNil(broadcast.messages)
    }

    func testReadyParentsWithoutEligibleChildrenLeaveBoardsUntouched() {
        let projectID = UUID()
        let parent = ProjectTask(projectId: projectID, title: "Parent", status: .pendingReview)
        let blocked = ProjectTask(
            projectId: projectID, parentTaskId: parent.id, title: "Blocked", attentionReason: "Needs attention"
        )
        appState.taskBoards[projectID] = TaskBoard(tasks: [parent, blocked])
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = appState.taskBoards
        } onChange: {
            changes.withLock { $0 += 1 }
        }

        appState.resumeReadyTaskDependencies()

        XCTAssertEqual(changes.withLock { $0 }, 0)
        XCTAssertTrue(appState.mobileTaskBoardBroadcastTasks.isEmpty)
        XCTAssertTrue(appState.isTaskQueueDispatchEnabled)
    }

    func testStartupStillAdvancesCrossProjectChildrenAndRepairsQueues() {
        let parent = ProjectTask(projectId: UUID(), title: "Parent", status: .pendingReview)
        let child = ProjectTask(projectId: UUID(), parentTaskId: parent.id, title: "Child")
        let stale = ProjectTask(projectId: parent.projectId, title: "Stale", status: .pending, isQueued: true)
        appState.taskBoards[parent.projectId] = TaskBoard(tasks: [parent, stale])
        appState.taskBoards[child.projectId] = TaskBoard(tasks: [child])

        appState.resumeReadyTaskDependencies()

        XCTAssertEqual(appState.task(id: child.id)?.status, .inProgress)
        XCTAssertEqual(appState.task(id: stale.id)?.isQueued, false)
    }

    func testOfflineRecipientSkipsReviewLoadsAfterDebounce() async throws {
        let project = makeProject("Board")
        appState.projects = [project]
        let task = ProjectTask(projectId: project.id, title: "Task", sessionKey: "run")
        appState.taskBoards[project.id] = TaskBoard(tasks: [task])
        let run = ChatSession(id: "run", projectId: project.id)
        let review = ChatSession(id: "review", projectId: project.id, parentThreadId: run.id)
        appState.allSessionSummaries = [run.summary, review.summary]
        let sync = MobileSyncService.shared
        let original = sync.pairedDevices
        defer { sync.pairedDevices = original }
        sync.pairedDevices = [PairedDevice(
            pubkeyHex: String(repeating: "a1", count: 32), displayName: "Phone", platform: "ios", pairedAt: .now
        )]

        appState.scheduleMobileTaskBoardBroadcast(for: project.id)
        let broadcast = try XCTUnwrap(appState.mobileTaskBoardBroadcastTasks[project.id])
        sync.pairedDevices[0].onlineState = .offline
        await broadcast.value

        let loadedReview = await persistence.beganLoadingSession(review.id)
        XCTAssertFalse(loadedReview)
        XCTAssertNil(appState.mobileTaskBoardBroadcastTasks[project.id])
    }

    func testMobileTaskSnapshotKeepsPlanSideChatsOutOfReviewFeedback() async {
        let project = makeProject("Board")
        appState.projects = [project]
        let plan = ChatSession(id: "plan", projectId: project.id, threadLabel: ChatSession.codingPlanLabel)
        let chat = ChatSession(id: "discussion", projectId: project.id, parentThreadId: plan.id,
                               threadLabel: ChatSession.sideChatLabel)
        let task = ProjectTask(projectId: project.id, title: "Plan backups", sessionKey: plan.id)
        appState.taskBoards[project.id] = TaskBoard(tasks: [task])
        appState.allSessionSummaries = [plan.summary, chat.summary]

        let snapshot = await appState.mobileTaskBoardSnapshot(for: project.id)

        XCTAssertEqual(snapshot.taskLinkedSessions[task.id.uuidString]?.map(\.id), [plan.id])
        let loadedSideChat = await persistence.beganLoadingSession(chat.id)
        XCTAssertFalse(loadedSideChat)
        XCTAssertTrue(appState.taskLinkedSessionIndex().contains(sessionID: chat.id))
    }

    func testMobileTaskSnapshotResolvesLinksAndReviewFeedback() async {
        let project = makeProject("Board")
        appState.projects = [project]
        appState.sessionIdRedirect = ["pending-run": "previous-run", "previous-run": "run", "pending-source": "source"]
        let task = ProjectTask(
            projectId: project.id, title: "Linked", sessionKey: "pending-run", sourceSessionKey: "pending-source"
        )
        let sameSource = ProjectTask(
            projectId: project.id, title: "Same run and source", sessionKey: "pending-run", sourceSessionKey: "run"
        )
        let missing = ProjectTask(projectId: project.id, title: "Missing", sessionKey: "missing")
        let unlinked = ProjectTask(projectId: project.id, title: "Unlinked")
        appState.taskBoards[project.id] = TaskBoard(tasks: [task, sameSource, missing, unlinked])

        let date = Date(timeIntervalSince1970: 1)
        let run = ChatSession(id: "run", projectId: project.id, title: "Run", updatedAt: date)
        let source = ChatSession(
            id: "source", projectId: project.id, title: "Source", updatedAt: date, parentThreadId: "previous-run"
        )
        let review = ChatSession(
            id: "review",
            projectId: project.id,
            messages: [ChatMessage(role: .assistant, content: "Looks good"), ChatMessage(role: .assistant, content: " ")],
            updatedAt: date.addingTimeInterval(1),
            parentThreadId: "pending-run",
            threadLabel: "Code Review"
        )
        let unrelated = ChatSession(id: "unrelated", projectId: project.id)
        appState.allSessionSummaries = [review.summary, source.summary, unrelated.summary, run.summary]
        await persistence.stubFullSession(review)

        let snapshot = await appState.mobileTaskBoardSnapshot(for: project.id)
        XCTAssertEqual(snapshot.taskSessionIDs, [task.id.uuidString: "run", sameSource.id.uuidString: "run"])
        XCTAssertEqual(snapshot.taskLinkedSessions[task.id.uuidString], [
            MobileTaskLinkedSession(id: "source", title: "Source", kind: .source),
            MobileTaskLinkedSession(id: "run", title: "Run", kind: .run),
            MobileTaskLinkedSession(id: "review", title: "Code Review", kind: .review, feedback: "Looks good"),
        ])
        XCTAssertEqual(snapshot.taskLinkedSessions[sameSource.id.uuidString]?.map(\.id), ["source", "run", "review"])
        XCTAssertEqual(snapshot.taskLinkedSessions[missing.id.uuidString], [])
        XCTAssertEqual(snapshot.taskLinkedSessions[unlinked.id.uuidString], [])
    }

    private func makeProject(_ name: String) -> Project {
        Project(name: name, path: "/tmp/\(name.lowercased())", gitHubRepo: nil)
    }

    private func streamState(isStreaming: Bool) -> SessionStreamState {
        var state = SessionStreamState()
        state.isStreaming = isStreaming
        return state
    }
}
