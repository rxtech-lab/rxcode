import Foundation
import RxCodeCore
import SwiftUI
import Testing
import ViewInspector
@testable import RxCodeChatKit

@MainActor
struct JSONUIChatTests {
    @Test func onlyUnambiguousButtonTargetsAreAccepted() throws {
        let current: [String: JSONValue] = ["type": "send_message", "text": " Continue "]
        #expect(JSONUIChatMessage(current)?.target == .current)
        #expect(JSONUIChatMessage(current)?.text == "Continue")
        let project = UUID()
        var route = current
        route["projectId"] = .string(project.uuidString)
        #expect(JSONUIChatMessage(route)?.target == .project(project, thread: nil, device: nil))
        route["deviceId"] = "key::wss://relay"
        route["threadId"] = "existing"
        #expect(JSONUIChatMessage(route)?.target == .project(project, thread: "existing", device: "key::wss://relay"))
        let link = ThreadDeepLink(sessionID: "chat/1", projectID: project)
        var linked = current
        linked["threadUrl"] = .string(link.url.absoluteString)
        #expect(JSONUIChatMessage(linked)?.target == .project(project, thread: "chat/1", device: nil))
        for extra: [String: JSONValue] in [
            ["projectId": "oops"], ["deviceId": "unknown"], ["threadId": "missing-project"],
            ["text": "  "], ["text": .string(String(repeating: "x", count: 32001))],
            ["permissionMode": "bypass"], ["threadUrl": "https://example.test"],
            ["threadUrl": .string(link.url.absoluteString), "projectId": .string(project.uuidString)]
        ] {
            let action = current.merging(extra) { _, new in new }
            #expect(JSONUIChatMessage(action) == nil)
            let spec = JSONUISpec(root: "b", elements: ["b": .init(type: "Button", props: ["action": .object(action)])])
            #expect(!spec.issues.isEmpty)
        }
        let alert = JSONUISpec(root: "a", elements: ["a": .init(type: "Alert", props: ["confirmAction": .object(current)])])
        #expect(!alert.issues.isEmpty)
    }

    @Test func miniAppRetainsChatButtonWithoutGrantingAnExecutableHandler() throws {
        let action: JSONValue = ["type": "send_message", "text": "Continue"]
        let spec: JSONValue = ["root": "send", "elements": [
            "send": ["type": "Button", "props": ["label": "Continue", "action": action]]
        ]]
        let code: JSONValue = ["id": .string(UUID().uuidString), "language": "javascript", "source": "return {};"]
        let tool = try JSONUITool.validated(["presentation": "mini_app", "app": code, "spec": spec])
        var app = try AgentApp(owner: "owner", title: "Test", host: "Mac", spec: tool.spec, code: AgentAppCode(json: code))
        app.state["action"] = ["type": "send_message", "text": "Other"]
        #expect(app.rendered.elements["send"]?.props["action"] == action)
        #expect(!app.accepts("send_message"))
    }

    @Test func runtimeProjectRowUsesNativeChatCardAndRequiresAHost() throws {
        let tool = ToolCall(id: "show", name: "ide__show_ui", input: [
            "spec": ["root": "send", "elements": [
                "send": ["type": "Button", "props": ["label": "Continue",
                    "action": ["type": "send_message", "text": "Run the tests."]]]
            ]]
        ], result: "Shown")
        let row = RuntimeToolRow(tool: tool, isStreaming: false, base: nil)
        let card = try row.inspect().find(JSONUIToolCard.self).actualView()
        let renderer = try card.inspect().find(JSONUIRenderer.self).actualView()
        let control = JSONUIControl(id: "send", element: try #require(renderer.spec.elements["send"]),
                                    interaction: JSONUIInteraction(spec: renderer.spec))
        let button = try control.inspect().find(JSONUIChatButton.self).actualView()
        #expect(button.message.text == "Run the tests.")
        #expect(button.message.target == .current)
        let disabled = try button.inspect().find(ViewType.Button.self).isDisabled()
        #expect(disabled)
    }

    @Test func concurrentTapIsIgnoredAndFailuresKeepTheirRequestID() async throws {
        let message = try #require(JSONUIChatMessage(["type": "send_message", "text": "Continue"]))
        let state = JSONUIInteraction(spec: Self.card)
        var calls = [UUID]()
        let target = JSONUIChatDelivery("Agent") { id in
            calls.append(id)
            if calls.count == 1 { throw JSONUIChatError.busy }
        }
        state.sendChat(message, id: "continue", to: target)
        state.sendChat(message, id: "continue", to: target)
        while state.chatSending { await Task.yield() }
        #expect(calls.count == 1)
        #expect(state.notice == JSONUIChatError.busy.localizedDescription)
        state.sendChat(message, id: "continue", to: target)
        while state.chatSending { await Task.yield() }
        #expect(calls.count == 2 && Set(calls).count == 1)
        #expect(state.notice == "Message sent.")
    }

    static let card = JSONUISpec(root: "review", elements: [
        "review": .init(type: "Stack", children: ["title", "summary", "continue", "project"]),
        "title": .init(type: "Heading", props: ["text": "Build review"]),
        "summary": .init(type: "Text", props: ["text": "The build passed. Where should I run the tests?"]),
        "continue": .init(type: "Button", props: ["label": "Continue in this chat",
            "action": ["type": "send_message", "text": "Run the tests here."]]),
        "project": .init(type: "Button", props: ["label": "Start a project chat",
            "action": ["type": "send_message", "text": "Run the tests.", "projectId": .string(UUID().uuidString)]])
    ])

    #if os(macOS)
    @Test func renderChatButtons() async throws {
        #expect(Self.card.issues.isEmpty)
        let view = JSONUIRenderer(spec: Self.card)
            .environment(\.jsonUIChatHost, { _ in JSONUIChatDelivery("Agent") { _ in } })
            .padding(24).frame(width: 470).background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.height >= 130)
        guard let path = ProcessInfo.processInfo.environment["RXCODE_CHAT_CAPTURE"] else { return }
        let window = NSWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(500))
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path))
    }
    #endif
}
