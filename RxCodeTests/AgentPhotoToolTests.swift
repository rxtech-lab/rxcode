import CryptoKit
import ImageIO
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

private struct AgentPhotoToolFixture: Encodable {
    let message: ChatMessage
    let ciphertext: Data
}

private actor PhotoUploadCalls {
    private(set) var data: [Data] = []
    func record(_ photo: Data) { data.append(photo) }
}

@MainActor
final class AgentPhotoToolTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+lm1sAAAAASUVORK5CYII=")!
    private let photoToolName = IDEToolRegistry.sendAttachmentTool.name

    func testBrowserScreenshotRestoresAndRetriesTheSameMobileImage() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (state, summary) = makeState(folder: folder)
        // The app's private store is outside the agent's working directory.
        let store = try makeTempFolder().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: store) }
        state.threadStore = .inMemory(baseURL: store)
        let input = try makeLandscapePNG()
        let tab = UUID()
        let capturedAt = Date(timeIntervalSince1970: 1_810_000_000)
        state.sessionIdRedirect["pending-browser"] = summary.id
        let id = try await state.postBrowserScreenshot(
            input, sessionKey: "pending-browser", tabID: tab, caption: "Results", requestID: "progress", capturedAt: capturedAt
        )
        // Even if the page changed before a lost response was retried, the request
        // refers to the original still.
        let retried = try await state.postBrowserScreenshot(
            png, sessionKey: summary.id, tabID: tab, caption: "Later", requestID: "progress"
        )
        XCTAssertEqual(id, retried)
        let messages = state.stateForSession(summary.id).messages
        XCTAssertEqual(messages.count, 1)
        let message = try XCTUnwrap(messages.first)
        XCTAssertTrue(message.isBrowserScreenshot)
        XCTAssertEqual(message.content, "Results")
        XCTAssertEqual(message.timestamp, capturedAt)
        let attachment = try XCTUnwrap(message.attachmentPaths.first)
        XCTAssertTrue(attachment.isImage)
        XCTAssertEqual(attachment.width, 420)
        XCTAssertEqual(attachment.height, 264)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: attachment.path)), input)
        let reader = ThreadStoreReader(container: state.threadStore.container)
        let persistence = PersistenceService(metaStore: state.core.metaStore, cliStore: state.core.cliStore,
                                             baseURL: folder, threadReader: reader)
        let restored = await persistence.loadFullSession(summary: summary, cwd: folder.path)
        XCTAssertEqual(restored?.messages, messages)
        let mobile = await state.fullMobileMessages(for: summary.id)
        XCTAssertEqual(mobile?.first?.attachedChatImagePaths, [attachment.path])

        func fetch(_ path: String) async throws -> AgentResultPayload {
            try await state.performPhoneAgentRequest(.init(operation: .fetchChatImage, chatImage: .init(
                sessionID: summary.id, messageID: id, path: path
            )))
        }
        state.agentPhotoUploader = { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await fetch(attachment.path)
            XCTFail("Unexpected mobile upload success")
        } catch IDEToolError.handlerFailed { }
        let reference = makeReference()
        let uploads = PhotoUploadCalls()
        state.agentPhotoUploader = { data in
            await uploads.record(data)
            return reference
        }
        do {
            _ = try await fetch(folder.appendingPathComponent("unrelated.png").path)
            XCTFail("The phone must request the exact image from the message")
        } catch AgentAttachmentTransfer.TransferError.invalid { }
        let result = try await fetch(attachment.path)
        XCTAssertEqual(result.attachment?.ticket, reference.ticket)
        let bytes = await uploads.data
        XCTAssertEqual(bytes, [input])
        XCTAssertEqual(state.stateForSession(summary.id).messages, messages)
    }

    func testUncaptionedBrowserScreenshotInParallelCodingThreads() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.threadStore = .inMemory(baseURL: folder)
        let project = Project(name: "Browser", path: folder.path)
        state.projects = [project]
        let first = ChatSession(id: "first", projectId: project.id, agentProvider: .codex, origin: .codexAppServer)
        let second = ChatSession(id: "second", projectId: project.id, agentProvider: .acp, origin: .acpAgent)
        state.allSessionSummaries = [first.summary, second.summary]
        for session in [first, second] {
            state.updateState(session.id) {
                $0.activeStreamId = UUID()
                $0.isStreaming = true
            }
        }
        let tab = UUID()
        func post(_ data: Data) async throws -> UUID {
            try await state.postBrowserScreenshot(data, sessionKey: first.id, tabID: tab, caption: nil, requestID: nil)
        }
        do {
            _ = try await post(Data())
            XCTFail("Empty captures must not create a message")
        } catch IDEToolError.handlerFailed { }
        let image = try makeLandscapePNG()
        let id = try await post(image)
        let duplicate = try await post(image)
        XCTAssertEqual(id, duplicate)
        let mobile = await state.fullMobileMessages(for: first.id)
        XCTAssertEqual(mobile?.map(\.id), [id])
        XCTAssertEqual(mobile?.first?.content, "")
        XCTAssertEqual(mobile?.first?.attachedChatImagePaths.count, 1)
        XCTAssertTrue(state.stateForSession(second.id).messages.isEmpty)
        let directory = state.threadStore.browserScreenshotsDirectory
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
        state.updateState(first.id) { $0.activeStreamId = nil }
        do {
            _ = try await post(image)
            XCTFail("A completed turn must not post again")
        } catch IDEToolError.handlerFailed { }
    }

    func testLinkedPreviewReadsOnlyTheNamedExternalImage() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("outside photo.png")
        try png.write(to: photo)
        let alias = folder.appendingPathComponent("alias.png")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: photo)
        try Data("not an image".utf8).write(to: folder.appendingPathComponent("text.png"))
        let reply = ChatMessage(role: .assistant, content: """
            [Preview](<\(photo.path)>) ![Relative](../outside%20photo.png)
            [Alias](../alias.png) [Invalid](../text.png)
            """)
        func read(_ path: String) throws -> Data {
            try AppState.readLinkedChatImage(path, in: reply, base: project)
        }
        XCTAssertEqual(try read(photo.path), png)
        XCTAssertEqual(try read("../outside photo.png"), png)
        XCTAssertThrowsError(try read("../alias.png"))
        XCTAssertThrowsError(try read("../text.png"))
        XCTAssertThrowsError(try read("./../outside photo.png"))

        let (state, summary) = makeState(folder: project)
        state.updateState(summary.id) { $0.messages = [reply] }
        let uploads = PhotoUploadCalls()
        let reference = makeReference()
        state.agentPhotoUploader = { bytes in
            await uploads.record(bytes)
            return reference
        }
        func fetch(preview: Bool?) async throws -> AgentResultPayload {
            try await state.performPhoneAgentRequest(.init(operation: .fetchChatImage, chatImage: .init(
                sessionID: summary.id, messageID: reply.id, path: photo.path, isLinkPreview: preview
            )))
        }
        do {
            _ = try await fetch(preview: nil)
            XCTFail("Automatic thumbnail requests must stay inside the workspace")
        } catch {}
        let sent = ToolCall(id: "linked-photo", name: "ide__agent_send_text",
                            input: ["text": .string(reply.content)], result: "Sent.")
        state.updateState(summary.id) { $0.messages[0].blocks = [.toolCall(sent)] }
        let result = try await fetch(preview: true)
        XCTAssertEqual(result.attachment?.ticket, reference.ticket)
        let uploaded = await uploads.data
        XCTAssertEqual(uploaded, [png])
    }

    func testRegisteredToolDispatchSendsOneNativeMessageAndRestoresClaudeHistory() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("synthetic.png")
        let input = try makeLandscapePNG()
        try input.write(to: source)
        let (state, summary) = makeState(folder: folder)
        let uploads = PhotoUploadCalls()
        let webP = try XCTUnwrap(WebPEncoder.encode(imageData: input))
        let key = SymmetricKey(size: .bits256)
        let ciphertext = try XCTUnwrap(AES.GCM.seal(webP, using: key).combined)
        let reference = AgentPhotoReference(ticket: "synthetic-tool-ticket", key: key.withUnsafeBytes { Data($0) },
                                            filename: "Mountain study.webp", size: webP.count,
                                            expiresAt: .now.addingTimeInterval(7 * 24 * 60 * 60))
        state.agentPhotoUploader = { bytes in
            await uploads.record(bytes)
            return reference
        }

        let tools = await state.ideAvailableTools(forSession: summary.id)
        XCTAssertTrue(tools.contains { $0.name == "send_attachment" })
        let localTools = await state.inProcessAgentTools(sessionKey: summary.id, role: .mainAgent)
        XCTAssertTrue(localTools.tools.contains { $0.name == photoToolName })
        let caption = "Here’s the mountain study."
        let arguments: JSONValue = .object([
            "path": .string(source.path), "request_id": .string("fixture-one"), "caption": .string(caption),
        ])
        let sent = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        try FileManager.default.removeItem(at: source)
        let retried = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        XCTAssertEqual(sent, retried)

        let messages = state.stateForSession(summary.id).messages
        let photo = try XCTUnwrap(messages.last)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(photo.role, .assistant)
        XCTAssertEqual(photo.agentPhoto, reference)
        XCTAssertEqual(photo.attachmentPaths, [])
        XCTAssertEqual(photo.content, caption)
        XCTAssertTrue(photo.toolCalls.isEmpty)
        let uploaded = await uploads.data
        XCTAssertEqual(uploaded, [input])
        let publicResult = try XCTUnwrap(sent["content"]?[0]?["text"]?.stringValue)
        XCTAssertFalse(publicResult.contains(source.path))
        XCTAssertFalse(publicResult.contains(reference.ticket))

        // CLI-owned sessions have no RxCode JSON transcript. The persisted photo
        // still appears on reopen and in the next mobile Agent transcript snapshot.
        let reader = ThreadStoreReader(container: state.threadStore.container)
        let persistence = PersistenceService(metaStore: state.core.metaStore, cliStore: state.core.cliStore,
                                             baseURL: folder, threadReader: reader)
        let reopened = await persistence.loadFullSession(summary: summary, cwd: folder.path)
        XCTAssertEqual(reopened?.messages, [photo])
        let mobile = await state.fullMobileMessages(for: summary.id)
        XCTAssertEqual(mobile, [photo])
        if let path = ProcessInfo.processInfo.environment["RXCODE_AGENT_PHOTO_TEST_EXPORT"] {
            let projected = try XCTUnwrap(mobile?.first)
            let fixture = AgentPhotoToolFixture(message: projected, ciphertext: ciphertext)
            try JSONEncoder().encode(fixture).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    func testToolRetriesARealPhotoWithinTheSameTurnAndKeepsFailuresOutOfChat() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try png.write(to: folder.appendingPathComponent("synthetic.png"))
        let (state, summary) = makeState(folder: folder)
        state.agentPhotoUploader = { _ in throw URLError(.notConnectedToInternet) }
        let arguments: JSONValue = .object(["path": .string("synthetic.png"), "caption": .string("Synthetic preview")])
        do {
            _ = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
            XCTFail("Unexpected upload success")
        } catch IDEToolError.handlerFailed { }
        XCTAssertTrue(state.stateForSession(summary.id).messages.isEmpty)

        let reference = makeReference()
        let uploads = PhotoUploadCalls()
        state.agentPhotoUploader = { bytes in
            await uploads.record(bytes)
            return reference
        }
        let first = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        let second = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        XCTAssertEqual(first, second)
        let uploaded = await uploads.data
        XCTAssertEqual(uploaded.count, 1)
        XCTAssertEqual(state.stateForSession(summary.id).messages.first?.content, "Synthetic preview")
    }

    func testToolRejectsOtherSessionsNonImagesAndSymlinkEscapes() async throws {
        let folder = try makeTempFolder()
        let outside = try makeTempFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: outside)
        }
        let privatePhoto = outside.appendingPathComponent("private.png")
        try png.write(to: privatePhoto)
        try Data("not a photo".utf8).write(to: folder.appendingPathComponent("invalid.png"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked.png"), withDestinationURL: privatePhoto)

        let (state, summary) = makeState(folder: folder)
        for path in [privatePhoto.path, "invalid.png", "linked.png"] {
            do {
                _ = try await state.ideHandleToolCall(name: photoToolName, arguments: .object(["path": .string(path)]), sessionKey: summary.id)
                XCTFail("Unauthorized or invalid photo accepted")
            } catch IDEToolError.invalidArguments { }
        }
        do {
            _ = try await state.ideHandleToolCall(name: photoToolName, arguments: .object(["path": .string("linked.png")]), sessionKey: "ordinary-project")
            XCTFail("Tool accepted an unrelated conversation")
        } catch IDEToolError.notSupported { }
        XCTAssertTrue(state.stateForSession(summary.id).messages.isEmpty)
    }

    func testMobileProjectionRemovesToolPathsAndKeepsOrdinaryChatTools() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (state, summary) = makeState(folder: folder)
        let photoCall = ToolCall(id: "tool-call", name: IDEToolRegistry.mcpToolPrefix + photoToolName,
                                 input: ["path": .string("/private/source.png")], result: "Private error data")
        state.updateState(summary.id) { $0.messages = [ChatMessage(role: .assistant, blocks: [.toolCall(photoCall)])] }
        let mobile = await state.fullMobileMessages(for: summary.id)
        XCTAssertEqual(mobile?.first?.blocks.first?.toolCall?.input, [:])
        XCTAssertEqual(mobile?.first?.blocks.first?.toolCall?.result, "Photo sent.")
        XCTAssertEqual(state.stateForSession(summary.id).messages.first?.blocks.first?.toolCall?.input, photoCall.input)
    }

    private func makeState(folder: URL) -> (AppState, ChatSession.Summary) {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.threadStore = .inMemory(baseURL: folder)
        let agent = AgentProfile(name: "Photo fixture", workingDirectory: folder.path)
        let session = ChatSession(id: UUID().uuidString, projectId: agent.id, agentProvider: .claudeCode, origin: .cliBacked)
        state.agentProfiles = [agent]
        state.agentHubLoaded = true
        state.allSessionSummaries = [session.summary]
        state.registerAgentSession(session.id, projectId: agent.id)
        state.updateState(session.id) {
            $0.agentProvider = .claudeCode
            $0.activeStreamId = UUID()
            $0.isStreaming = true
        }
        return (state, session.summary)
    }

    private func makeLandscapePNG() throws -> Data {
        let width = 420
        let height = 264
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.26, green: 0.55, blue: 0.82, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 1, green: 0.83, blue: 0.49, alpha: 1)
        context.fillEllipse(in: CGRect(x: 310, y: 169, width: 60, height: 60))
        context.setFillColor(red: 0.27, green: 0.37, blue: 0.58, alpha: 1)
        context.move(to: CGPoint(x: 0, y: 58))
        for peak in [CGPoint(x: 128, y: 187), CGPoint(x: 240, y: 74), CGPoint(x: 308, y: 146), CGPoint(x: 420, y: 58)] {
            context.addLine(to: peak)
        }
        context.closePath()
        context.fillPath()
        context.setFillColor(red: 0.14, green: 0.39, blue: 0.40, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 57))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func makeTempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeReference() -> AgentPhotoReference {
        .init(ticket: "synthetic-ticket", key: Data(repeating: 1, count: 32), filename: "Photo.webp",
              size: 12, expiresAt: Date.now.addingTimeInterval(7 * 24 * 60 * 60))
    }
}
