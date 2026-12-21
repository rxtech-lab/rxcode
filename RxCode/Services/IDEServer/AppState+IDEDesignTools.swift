import AppKit
import ImageIO
import RxCodeCore
import WebKit

extension AppState {
    func handleDesignTool(_ name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        let key = resolveCurrentSessionId(sessionKey)
        if name.hasPrefix("ide__browser_") { return try await browserTool(name, arguments, thread: key) }
        let contexts = designSessions.values.filter { $0.window != nil }
        let exact = contexts.filter { context in
            guard let w = context.window else { return false }
            return resolveCurrentSessionId(w.currentSessionId ?? w.newSessionKey) == key
        }
        let project = allSessionSummaries.first { $0.id == key }?.projectId ?? threadStore.fetch(id: key)?.projectId
        let candidates = exact.isEmpty ? contexts.filter { project != nil && $0.window?.selectedProject?.id == project } : exact
        guard candidates.count == 1, let design = candidates.first, let window = design.window else {
            throw IDEToolError.handlerFailed("Open this thread in one workspace window so the tool can target its browser and inspector.")
        }
        if name == "ide__swiftui_preview" || name == "ide__document_preview" {
            guard let path = window.selectedProject?.path, let relative = arguments["path"]?.stringValue else {
                throw IDEToolError.invalidArguments("Select a project and provide a file path.")
            }
            let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            let file = URL(fileURLWithPath: relative, relativeTo: root.appendingPathComponent("", isDirectory: true)).standardizedFileURL.resolvingSymlinksInPath()
            guard file.path.hasPrefix(root.path + "/"), (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw IDEToolError.invalidArguments("Choose an existing file within the project.")
            }
            let preview = design.preview(for: key)
            let isOpen = design.openThreadID.map(resolveCurrentSessionId) == key
            if isOpen {
                window.revealInspector(.preview)
                showRightSidebar = true
            }
            if name == "ide__document_preview" {
                await preview.open(.document(file))
                return textResult(isOpen
                    ? "Opened \(file.lastPathComponent) in the preview inspector."
                    : "Saved \(file.lastPathComponent) to this thread's previews.")
            }
            let index = arguments["preview_index"]?.numberValue ?? 0
            guard (0...999).contains(index), index.rounded() == index else { throw IDEToolError.invalidArguments("Invalid preview index.") }
            let source = WorkspacePreviewSession.Source.swift(file: file, root: root, index: Int(index), workspace: arguments["xcode_tab"]?.stringValue ?? "", scheme: arguments["scheme"]?.stringValue ?? "")
            await preview.open(source)
            guard preview.source == source, let image = preview.image, let data = designPNG(image) else {
                throw IDEToolError.handlerFailed(preview.error ?? "The preview selection changed.")
            }
            return try Self.designImageResult(data)
        }
        let isMac = name.hasPrefix("ide__app_")
        if name == "ide__app_list_windows" || name == "ide__simulator_list" {
            guard let platform = isMac ? .macOS : DesignTarget.Platform(rawValue: arguments["platform"]?.stringValue ?? ""),
                  isMac || platform != .macOS else { throw IDEToolError.invalidArguments("Use iOS or Android.") }
            let targets = try await design.devices.targets(platform)
            return .array(targets.map { .object(["target_id": .string($0.id), "name": .string($0.name)]) })
        }
        guard let id = arguments["target_id"]?.stringValue, let prefix = id.split(separator: ":").first,
              let platform = DesignTarget.Platform(rawValue: String(prefix)), isMac == (platform == .macOS),
              let target = try await design.devices.targets(platform).first(where: { $0.id == id }) else {
            throw IDEToolError.invalidArguments("List running targets and use a current target_id.")
        }
        if name.hasSuffix("_type") {
            guard let text = arguments["text"]?.stringValue else { throw IDEToolError.invalidArguments("Provide text.") }
            try await design.devices.type(text, in: target)
            return textResult("Typed in \(target.name).")
        }
        let frame = try await design.devices.capture(target)
        if name.hasSuffix("_screenshot") { return try Self.designImageResult(frame) }
        guard let x = arguments["x"]?.numberValue, let y = arguments["y"]?.numberValue,
              (0..<1).contains(x), (0..<1).contains(y), let bitmap = NSBitmapImageRep(data: frame) else {
            throw IDEToolError.invalidArguments("Use x and y fractions from 0 up to, but excluding, 1.")
        }
        let point = CGPoint(x: x, y: y), pixels = CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        if name.hasSuffix("_inspect") { return textResult(try await design.devices.inspect(target, at: point, pixels: pixels)) }
        try await design.devices.tap(target, at: point, pixels: pixels)
        return textResult("Clicked \(target.name).")
    }

    private func browserTool(_ name: String, _ args: JSONValue, thread: String) async throws -> JSONValue {
        func info(_ session: AgentBrowserSession) -> JSONValue {
            let tab = session.tab
            return .object(["tab_id": .string(tab.id.uuidString), "title": .string(tab.title),
                            "url": tab.address.map { .string($0.absoluteString) } ?? .null,
                            "selected": .bool(true), "shared": .bool(session.shared)])
        }
        let url = args["url"]?.stringValue.flatMap(WorkspaceBrowser.webAddress)
        if name == "ide__browser_tabs" {
            guard let session = agentBrowsers[thread] else { return .array([]) }
            try session.validate()
            return .array([info(session)])
        }
        let session: AgentBrowserSession
        if name == "ide__browser_open" {
            guard url != nil else { throw IDEToolError.invalidArguments("Provide a web address.") }
            session = agentBrowsers.open(for: thread)
        } else {
            guard let id = args["tab_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                  let active = agentBrowsers[thread], active.tab.id == id else {
                throw IDEToolError.invalidArguments("This thread has no access to that tab. List its tabs or ask the user to share again.")
            }
            session = active
        }
        let tab = session.tab
        if name == "ide__browser_close_tab" {
            session.end()
            return textResult(session.shared ? "Released the shared tab." : "Closed the agent tab.")
        }
        let turnID = sessionStates[thread]?.activeStreamId
        return try await session.perform {
            switch name {
            case "ide__browser_select_tab": return info(session)
            case "ide__browser_open", "ide__browser_navigate":
                let action = name == "ide__browser_open" ? "open" : args["action"]?.stringValue ?? ""
                try await session.navigate(action, url: url)
                if session.ended { return textResult("Navigation was dispatched before browser access ended.") }
                return info(session)
            default: break
            }
            try await session.waitForPage()
            let revision = session.revision
            switch name {
            case "ide__browser_inspect":
                let result = try await tab.inspectPage("elements", access: session)
                try session.validate()
                return result
            case "ide__browser_click", "ide__browser_type", "ide__browser_scroll":
                let selector = args["selector"]?.stringValue ?? ""
                let operation = String(name.dropFirst("ide__browser_".count))
                guard operation == "scroll" || !selector.isEmpty else {
                    throw IDEToolError.invalidArguments("Provide an HTML selector.")
                }
                let delta = CGPoint(x: args["delta_x"]?.numberValue ?? 0, y: args["delta_y"]?.numberValue ?? 0)
                if operation == "scroll", delta == .zero {
                    throw IDEToolError.invalidArguments("Provide a nonzero delta_x or delta_y in CSS pixels.")
                }
                if operation == "type", args["text"]?.stringValue == nil {
                    throw IDEToolError.invalidArguments("Provide text.")
                }
                session.feed.beginAction()
                defer { session.feed.finishAction() }
                let result = try await tab.inspectPage(operation, selector: selector,
                                                       text: args["text"]?.stringValue ?? "", point: delta, access: session)
                await session.feed.confirm(result, selector: selector, revision: revision, session: session)
                var fields = result.objectValue ?? [:]
                fields["key"] = nil
                if session.ended { fields["access"] = .string("Action dispatched before access ended. Share the tab again to continue.") }
                return .object(fields)
            case "ide__browser_screenshot":
                let capturedAt = Date()
                let image = try await session.snapshot()
                let (result, chatData) = try await Task.detached(priority: .userInitiated) {
                    guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                        throw IDEToolError.handlerFailed("The screenshot could not be encoded. Capture again.")
                    }
                    let result = try Self.designImageResult(data)
                    let thumbnail = result["content"]?.arrayValue?.first?["data"]?.stringValue
                    let chatData = data.count <= 20 * 1024 * 1024 ? data : thumbnail.flatMap { Data(base64Encoded: $0) } ?? data
                    return (result, chatData)
                }.value
                try session.validate()
                guard revision == session.revision else {
                    throw IDEToolError.handlerFailed("The page changed during capture. Capture again.")
                }
                guard args["post_to_chat"]?.boolValue == true else { return result }
                let role = agentToolRole(forSession: thread)
                guard role == .mainAgent || role == .direct else {
                    throw IDEToolError.notSupported("Only the agent in the user's thread can post a screenshot.")
                }
                let status: String
                do {
                    guard let turnID, sessionStates[resolveCurrentSessionId(thread)]?.activeStreamId == turnID else {
                        throw IDEToolError.handlerFailed("The requesting turn ended. Request a new screenshot.")
                    }
                    let id = try await postBrowserScreenshot(chatData, sessionKey: thread, tabID: tab.id,
                                                            caption: args["caption"]?.stringValue,
                                                            requestID: args["request_id"]?.stringValue, capturedAt: capturedAt)
                    status = "Saved screenshot \(id.uuidString) in this thread. Paired devices can request an encrypted copy from this Mac."
                } catch {
                    status = "Screenshot captured. Posting failed. \(error.localizedDescription) Retry with the same request_id."
                }
                let blocks = result["content"]?.arrayValue ?? []
                return .object(["content": .array(blocks + [.object(["type": .string("text"), "text": .string(status)])])])
            default: throw IDEToolError.unknownTool(name)
            }
        }
    }

    nonisolated private static func designImageResult(_ data: Data) throws -> JSONValue {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1600,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw IDEToolError.handlerFailed("The screenshot could not be decoded.")
        }
        return .object(["content": .array([.object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string(png.base64EncodedString())])])])
    }
}
