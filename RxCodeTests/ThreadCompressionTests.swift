import AppKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class ThreadCompressionTests: XCTestCase {
    private var root: URL!
    private var threads: ThreadStore!
    private var store: PersistenceService!
    private let project = UUID()
    private let created = Date(timeIntervalSince1970: 1_700_000_000)
    private let prompt = ChatMessage(role: .user, content: "Check the build")

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        threads = ThreadStore.inMemory(baseURL: root)
        let meta = SessionMetaStore()
        store = PersistenceService(metaStore: meta, cliStore: CLISessionStore(metaStore: meta),
                                   baseURL: root, threadReader: ThreadStoreReader(container: threads.container))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        store = nil
        threads = nil
    }

    private func session(_ id: String, _ messages: [ChatMessage]) -> ChatSession {
        ChatSession(id: id, projectId: project, title: "Build", messages: messages,
                    createdAt: created, updatedAt: created.addingTimeInterval(Double(messages.count)),
                    agentProvider: .codex, origin: .codexAppServer)
    }

    private func writePlain(_ value: ChatSession) throws -> Data {
        let url = store.sessionURL(sessionId: value.id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        try data.write(to: url)
        return data
    }

    func testCompressionPreservesToolPayloadsAndSummaryAcrossEdits() async throws {
        let input = String(repeating: "Sources/Example.swift\n", count: 2000)
        let call = ToolCall(id: "build", name: "Bash", input: ["command": .string(input)],
                            result: String(repeating: "🧪 test failed\n", count: 4000), isError: true)
        var reply = ChatMessage(role: .assistant, blocks: [.text("Running"), .toolCall(call), .text("Done")])
        reply.attachmentPaths = [AttachmentInfo(name: "a.png", path: "/files/a.png", type: "image")]
        let saved = session("large", [prompt, reply])
        let original = try writePlain(saved)
        threads.upsert(saved.summary)
        let result = try await store.compressThreads()
        XCTAssertEqual(result.compressed, 1)
        let url = store.sessionURL(sessionId: saved.id)
        let compressed = try Data(contentsOf: url)
        XCTAssertEqual(result.bytesSaved, Int64(original.count - compressed.count))
        XCTAssertLessThan(compressed.count, original.count / 2)
        let summaries = await store.loadAllLegacySessionSummaries()
        XCTAssertEqual(summaries, [saved.summary])
        let loaded = await store.loadFullSession(summary: saved.summary, cwd: "/")
        var reopened = try XCTUnwrap(loaded)
        XCTAssertEqual(reopened.messages.last?.toolCalls, [call])
        XCTAssertEqual(reopened.messages.last?.attachmentPaths, reply.attachmentPaths)
        XCTAssertEqual(reopened.messages.last?.blocks, reply.blocks)
        let second = try await store.compressThreads()
        XCTAssertEqual(second.bytesSaved, 0)
        XCTAssertEqual(try Data(contentsOf: url), compressed)
        reopened.title = "Renamed"
        try await store.saveSession(reopened)
        XCTAssertLessThan(try Data(contentsOf: url).count, original.count / 2)
        XCTAssertEqual(store.loadSessionSync(sessionId: saved.id)?.title, "Renamed")
        try await store.deleteSession(projectId: project, sessionId: saved.id, origin: saved.origin, cwd: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testOnlyUnindexedExactPrefixesAreRemoved() async throws {
        let latest = session("current", [prompt, ChatMessage(role: .assistant, content: "Done")])
        let indexed = session("another", [prompt])
        threads.upsert(latest.summary)
        threads.upsert(indexed.summary)
        try await store.saveSession(latest)
        try await store.saveSession(indexed)
        try await store.saveSession(session("stale", [prompt]))
        var changed = prompt
        changed.content = "Other request"
        try await store.saveSession(session("fork", [changed]))
        let result = try await store.compressThreads()
        XCTAssertEqual(result.removed, 1)
        XCTAssertNil(store.loadSessionSync(sessionId: "stale"))
        XCTAssertEqual(store.loadSessionSync(sessionId: "fork")?.messages.first?.content, changed.content)
        XCTAssertNotNil(store.loadSessionSync(sessionId: indexed.id))
        XCTAssertNotNil(store.loadSessionSync(sessionId: latest.id))
    }

    func testUnknownMessageFieldsPreventRemovalAndSurviveCompression() async throws {
        let latest = session("latest", [prompt])
        threads.upsert(latest.summary)
        try await store.saveSession(latest)
        let plain = try writePlain(session("future", [prompt]))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        var messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        messages[0]["additionalContext"] = String(repeating: "future ", count: 3000)
        object["messages"] = messages
        let original = try JSONSerialization.data(withJSONObject: object)
        let url = store.sessionURL(sessionId: "future")
        try original.write(to: url)
        let result = try await store.compressThreads()
        XCTAssertEqual(result.removed, 0)
        XCTAssertEqual(result.compressed, 1)
        let document = try SessionDocument.decoder().decode(SessionDocument.self, from: Data(contentsOf: url))
        XCTAssertEqual(document.originalJSON, original)
    }

    func testFailedPromotionKeepsTheOnlyCopy() async throws {
        let previous = session("previous", [prompt])
        try await store.saveSession(previous)
        let destination = store.sessionURL(sessionId: "new")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            try await store.saveSession(session("new", [prompt]), replacing: [previous.id])
            XCTFail("Expected the directory at the destination to block the atomic save")
        } catch {
            XCTAssertNotNil(store.loadSessionSync(sessionId: previous.id))
        }
    }

    func testInterruptedAndInvalidFilesStayUntouched() async throws {
        let interrupted = session("active", [prompt, ChatMessage(role: .assistant, content: String(repeating: "abc", count: 5000))])
        let data = try writePlain(interrupted)
        threads.upsert(interrupted.summary)
        threads.setTurnOutcome(sessionID: interrupted.id, unfinished: true)
        let broken = store.sessionURL(sessionId: "broken")
        let malformed = Data(#"{"rxcodeLZFSE1":"bad"}"#.utf8)
        try malformed.write(to: broken)
        let result = try await store.compressThreads()
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(try Data(contentsOf: broken), malformed)
        XCTAssertEqual(try Data(contentsOf: store.sessionURL(sessionId: interrupted.id)), data)
    }

    func testPromotionWaitsForSaveAndRejectsStaleWrites() async throws {
        let app = AppState(persistence: store, startBackgroundServices: false)
        let old = session(UUID().uuidString, [prompt])
        let current = UUID().uuidString
        let window = WindowState()
        try await store.saveSession(old)
        app.allSessionSummaries = [old.summary]
        app.threadStore.upsert(old.summary)
        app.updateState(old.id) { $0.messages = old.messages; $0.agentProvider = .codex }
        app.promoteStreamingThread(from: old.id, to: current, cwd: "/", in: window)
        XCTAssertNotNil(store.loadSessionSync(sessionId: old.id))
        await app.saveSession(sessionId: current, projectId: project, messages: old.messages)
        await app.saveSession(sessionId: old.id, projectId: project, messages: old.messages)
        XCTAssertNil(store.loadSessionSync(sessionId: old.id))
        XCTAssertNotNil(store.loadSessionSync(sessionId: current))
        app.threadStore.delete(id: current)
    }

    func testStorageSheet() async throws {
        let host = NSHostingController(rootView: CacheStorageSheet(workspaceManager: WorkspaceManager()))
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let window = NSWindow(contentViewController: host)
        parent.isReleasedWhenClosed = false
        window.isReleasedWhenClosed = false
        parent.orderBack(nil)
        parent.beginSheet(window, completionHandler: nil)
        defer {
            parent.endSheet(window)
            parent.close()
        }
        try await Task.sleep(for: .milliseconds(500))
        let view = try XCTUnwrap(window.contentView?.superview)
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "Storage and Cache"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
