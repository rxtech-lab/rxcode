import CryptoKit
import Foundation
import ImageIO
import RxCodeCore
import RxCodeSync
import UniformTypeIdentifiers

extension AppState {
    /// Save a local original even when there is no phone connected. Paired viewers
    /// use fetchChatImage to get a fresh encrypted copy on demand, including after
    /// a previous transfer expires. The tool never receives a path or a transfer key.
    func postBrowserScreenshot(
        _ data: Data, sessionKey: String, tabID: UUID, caption: String?, requestID: String?, capturedAt: Date = .now
    ) async throws -> UUID {
        let store = threadStore
        let sessionID = resolveCurrentSessionId(sessionKey)
        guard let turnID = sessionStates[sessionID]?.activeStreamId else {
            throw IDEToolError.handlerFailed("The requesting turn ended before the screenshot could be posted.")
        }
        let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestID = requestID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard caption.utf8.count <= 8192, requestID.map({ (1...128).contains($0.utf8.count) }) ?? true else {
            throw IDEToolError.invalidArguments("Use a caption up to 8192 bytes and a request_id of 1 to 128 bytes.")
        }

        let messageID = await Task.detached(priority: .utility) {
            let parts = requestID.map { ["request", $0] }
                ?? [turnID.uuidString, Data(SHA256.hash(data: data)).base64EncodedString(), caption]
            return Self.agentPhotoMessageID(scope: tabID, parts: ["browser"] + parts)
        }.value
        func currentSession() throws -> String {
            try Task.checkCancellation()
            let current = resolveCurrentSessionId(sessionKey)
            guard threadStore === store, sessionStates[current]?.activeStreamId == turnID else {
                throw IDEToolError.handlerFailed("The requesting turn changed before the screenshot could be posted.")
            }
            return current
        }
        let currentID = try currentSession()
        if store.sentAgentPhoto(id: messageID, sessionID: currentID) != nil { return messageID }
        guard pendingAgentPhotoMessages.insert(messageID).inserted else {
            throw IDEToolError.handlerFailed("This screenshot is being saved. Retry with the same request_id.")
        }
        defer { pendingAgentPhotoMessages.remove(messageID) }

        let folder = store.browserScreenshotsDirectory
        let file = folder.appendingPathComponent("Screenshot-\(UUID().uuidString).png")
        let attachment = try await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw IDEToolError.handlerFailed("The browser capture was unreadable. Capture the page again.")
            }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                       attributes: [.posixPermissions: 0o700])
                try data.write(to: file, options: .atomic)
            } catch {
                throw IDEToolError.handlerFailed("Could not save the screenshot on this Mac. Check storage and retry.")
            }
            return AttachmentInfo(name: String(localized: "Browser screenshot"), path: file.path, type: "image",
                                  width: image.width, height: image.height)
        }.value
        do {
            let destination = try currentSession()
            var message = ChatMessage(id: messageID, role: .assistant, content: caption,
                                      isResponseComplete: true, timestamp: capturedAt)
            message.isBrowserScreenshot = true
            message.attachmentPaths = [attachment]
            try publishChatPhoto(message, sessionID: destination)
            return messageID
        } catch {
            await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: file) }.value
            throw error
        }
    }

    func sendPersonalAgentPhoto(agent: AgentProfile, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        guard let sessionID = agentRelaySessionID(for: sessionKey),
              agentToolRole(forSession: sessionID) == .mainAgent,
              let turnID = sessionStates[sessionID]?.activeStreamId else {
            throw IDEToolError.notSupported("Send photos from the current personal Agent conversation.")
        }
        guard let values = arguments.objectValue,
              Set(values.keys).isSubset(of: ["path", "caption", "request_id"]),
              let path = values["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty, !path.utf8.contains(0) else {
            throw IDEToolError.invalidArguments("Pass a readable image path in this conversation.")
        }
        let caption = values["caption"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestID = values["request_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard caption.utf8.count <= 8_192, requestID == nil || (1...128).contains(requestID?.utf8.count ?? 0) else {
            throw IDEToolError.invalidArguments("Use a short caption and a non-empty request ID of at most 128 characters.")
        }

        // An explicit retry can recover the existing message even after the local file is removed.
        let requestedID = requestID.map { Self.agentPhotoMessageID(scope: agent.id, parts: ["request", $0]) }
        if let requestedID, threadStore.sentAgentPhoto(id: requestedID, sessionID: sessionID) != nil {
            return sentAgentPhotoResult(requestedID)
        }

        let root = URL(fileURLWithPath: agentWorkingDirectory(agent), isDirectory: true)
        let worktree = allSessionSummaries.first { $0.id == sessionID }?.worktreePath
        let allowedAttachments = Set(
            (sessionStates[sessionID]?.messages ?? []).flatMap(\.attachmentPaths).filter(\.isImage).map(\.path)
        )
        let roots = [root] + (worktree.map { [URL(fileURLWithPath: $0, isDirectory: true)] } ?? [])
        let base = roots.last ?? root
        let source = URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL.path
        guard !caption.contains(source) else {
            throw IDEToolError.invalidArguments("Remove the local file path from the caption.")
        }
        let bytes = try await Task.detached(priority: .utility) {
            try Self.readPersonalAgentPhoto(path, base: base, roots: roots, attachedPaths: allowedAttachments)
        }.value
        // MCP request IDs are connection-local and in-process tools don't receive model call IDs.
        // Identical photo and caption retries within one turn still resolve to the same message.
        let messageID = requestedID ?? Self.agentPhotoMessageID(
            scope: agent.id, parts: [turnID.uuidString, Data(SHA256.hash(data: bytes)).base64EncodedString(), caption]
        )
        try Task.checkCancellation()
        let activeSessionID = try currentAgentPhotoSession(sessionKey: sessionKey, agentID: agent.id, turnID: turnID)
        if threadStore.sentAgentPhoto(id: messageID, sessionID: activeSessionID) != nil {
            return sentAgentPhotoResult(messageID)
        }
        guard pendingAgentPhotoMessages.insert(messageID).inserted else {
            throw IDEToolError.handlerFailed("This photo is already being sent. Wait for the send to finish before retrying.")
        }
        defer { pendingAgentPhotoMessages.remove(messageID) }
        let account = agentRelayAccountID
        let photo = try await uploadPersonalAgentPhoto(bytes)
        try Task.checkCancellation()
        let completedSessionID = try currentAgentPhotoSession(sessionKey: sessionKey, agentID: agent.id, turnID: turnID)
        guard account == agentRelayAccountID else {
            throw IDEToolError.handlerFailed("The Flowcy account changed before the photo could be sent.")
        }

        let message = ChatMessage(id: messageID, role: .assistant, content: caption, isResponseComplete: true, agentPhoto: photo)
        try publishChatPhoto(message, sessionID: completedSessionID)
        return sentAgentPhotoResult(messageID)
    }

    /// Persist separately from provider history so CLI-backed threads also restore local images.
    private func publishChatPhoto(_ message: ChatMessage, sessionID: String) throws {
        if threadStore.fetch(id: sessionID) == nil,
           let summary = allSessionSummaries.first(where: { $0.id == sessionID }) {
            threadStore.upsert(summary)
        }
        do {
            try threadStore.persistAgentPhoto(message, sessionID: sessionID)
        } catch {
            throw IDEToolError.handlerFailed("RxCode could not save the photo in this conversation.")
        }
        flushPendingUpdates(for: sessionID, forceText: true)
        updateState(sessionID) { $0.messages.append(message) }
        mobileFullMessageCache = nil
    }

    private func currentAgentPhotoSession(sessionKey: String, agentID: UUID, turnID: UUID) throws -> String {
        guard let sessionID = agentRelaySessionID(for: sessionKey),
              agentContext(forSession: sessionID)?.agent.id == agentID,
              sessionStates[sessionID]?.activeStreamId == turnID else {
            throw IDEToolError.handlerFailed("The Agent conversation changed before the photo could be sent.")
        }
        return sessionID
    }

    func uploadPersonalAgentPhoto(_ bytes: Data) async throws -> AgentPhotoReference {
        do {
            if let agentPhotoUploader { return try await agentPhotoUploader(bytes) }
            guard let token = await rxAuth.accessToken() else {
                throw IDEToolError.notSupported("Sign in to Flowcy on your Mac to send photos.")
            }
            // A generic filename keeps source names, paths and credentials out of chat metadata.
            return try await AgentAttachmentTransfer.uploadAgentPhoto(bytes, filename: "Photo.webp", token: token)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as IDEToolError {
            throw error
        } catch let error as AgentAttachmentTransfer.TransferError {
            throw IDEToolError.handlerFailed(error.localizedDescription)
        } catch {
            throw IDEToolError.handlerFailed("The photo upload failed. Check your connection and retry the send.")
        }
    }

    private func sentAgentPhotoResult(_ id: UUID) -> JSONValue {
        jsonTextResult(.object([
            "status": .string("sent"),
            "message_id": .string(id.uuidString),
            "note": .string("The photo is already in the conversation. Continue without repeating it."),
        ]))
    }

    nonisolated static func readPersonalAgentPhoto(
        _ path: String, base: URL, roots: [URL], attachedPaths: Set<String>
    ) throws -> Data {
        let source = URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL
        let authorizedRoots = roots + (attachedPaths.contains(source.path) ? [source.deletingLastPathComponent()] : [])
        for root in authorizedRoots {
            // ExtensionFileAccess walks open directory descriptors and rejects symlink/hard-link escapes,
            // non-regular files, protected paths and oversized files.
            let lexical = root.standardizedFileURL.path
            let resolved = root.resolvingSymlinksInPath().standardizedFileURL.path
            guard let prefix = [lexical, resolved].map({ $0 == "/" ? "/" : $0 + "/" })
                .first(where: { source.path.hasPrefix($0) }) else { continue }
            return try readPhotoData(root: root, relativePath: String(source.path.dropFirst(prefix.count)))
        }
        throw IDEToolError.invalidArguments("Choose a photo in this conversation folder or one already attached to the conversation.")
    }

    nonisolated static func readPhotoData(root: URL, relativePath: String) throws -> Data {
        let bytes: Data
        do {
            bytes = try ExtensionFileAccess(projectRoot: root).read(relativePath)
        } catch ExtensionFileAccess.Failure.tooLarge {
            throw IDEToolError.invalidArguments("Choose a source photo of 20 MB or less.")
        } catch {
            throw IDEToolError.invalidArguments("RxCode cannot read that photo in this conversation.")
        }
        guard let image = CGImageSourceCreateWithData(bytes as CFData, nil),
              let identifier = CGImageSourceGetType(image),
              UTType(identifier as String)?.conforms(to: .image) == true,
              CGImageSourceGetCount(image) > 0 else {
            throw IDEToolError.invalidArguments("Choose a readable photo.")
        }
        return bytes
    }

    private nonisolated static func agentPhotoMessageID(scope: UUID, parts: [String]) -> UUID {
        let bytes = (try? JSONEncoder().encode([scope.uuidString] + parts)) ?? Data()
        let h = Array(SHA256.hash(data: bytes))
        return UUID(uuid: (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7],
                           h[8], h[9], h[10], h[11], h[12], h[13], h[14], h[15]))
    }
}
