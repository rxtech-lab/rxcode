import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class JSONUIChatVisualTests: XCTestCase {
    func testDeviceAndProjectMustStillMatchAtConfirmation() async throws {
        let state = MobileAppState()
        let mac = PairedDesktop(pubkeyHex: "one", displayName: "Mac", pairedAt: .now, relayURL: "wss://test")
        state.pairedDesktops = [mac]
        state.pairedDesktopPubkey = mac.pubkeyHex
        let host = state.pairedChatHost()
        let link = ThreadDeepLink(sessionID: "thread", projectID: UUID())
        let action = try XCTUnwrap(JSONUIChatMessage(["type": "send_message", "text": "Check",
            "threadUrl": .string(link.url.absoluteString), "deviceId": .string(mac.id)]))
        let delivery = try host(action)
        XCTAssertTrue(delivery.destination.contains(mac.displayName))
        state.pairedDesktops = []
        do {
            try await delivery.send(UUID())
            XCTFail("A removed pairing must never receive the request")
        } catch JSONUIChatError.stale {}
        XCTAssertThrowsError(try state.pairedChatHost()(action))
        XCTAssertNil(state.pendingDeepLink)
    }

    func testPairedProjectLinkOpensOnlyAfterMatchingReceipt() async throws {
        let state = MobileAppState()
        let mac = PairedDesktop(pubkeyHex: "one", displayName: "Mac", pairedAt: .now, relayURL: "wss://test")
        state.pairedDesktops = [mac]
        state.pairedDesktopPubkey = mac.pubkeyHex
        state.isPaired = true
        state.connectionState = .connected
        state.hasReceivedInitialSnapshot = true
        let project = Project(name: "Demo", path: "/demo")
        state.projects = [project]
        state.sessions = [.init(id: "original", projectId: project.id, title: "Tests", updatedAt: .now,
                                isPinned: false, isArchived: false)]
        let link = ThreadDeepLink(sessionID: "original", projectID: project.id)
        let message = try XCTUnwrap(JSONUIChatMessage(["type": "send_message", "text": "Check",
            "threadUrl": .string(link.url.absoluteString), "deviceId": .string(mac.id)]))
        let requestID = UUID()
        state.latestAgentResult = AgentResultPayload(clientRequestID: requestID, ok: false, error: "Busy")
        func delivery(accepted: String) throws -> JSONUIChatDelivery {
            let host = state.pairedChatHost { workspace, request in
                XCTAssertNil(workspace.latestAgentResult)
                XCTAssertNil(workspace.pendingDeepLink)
                XCTAssertEqual(workspace.activePairedDesktop?.id, mac.id)
                XCTAssertEqual(request.clientRequestID, requestID)
                XCTAssertEqual(request.chatProjectID, project.id)
                XCTAssertEqual(request.messageSessionID, "original")
                XCTAssertEqual(request.operation, .sendChatAction)
                XCTAssertEqual(request.text, "Check")
                return AgentResultPayload(clientRequestID: request.clientRequestID, ok: true, sessionID: accepted)
            }
            return try host(message)
        }
        do {
            try await delivery(accepted: "wrong").send(requestID)
            XCTFail("A mismatched receipt must never change the selected chat")
        } catch JSONUIChatError.stale {}
        XCTAssertNil(state.pendingDeepLink)
        try await delivery(accepted: "original").send(requestID)
        XCTAssertEqual(state.pendingDeepLink?.projectID, project.id)
        XCTAssertEqual(state.pendingDeepLink?.sessionID, "original")
        XCTAssertEqual(state.pendingDeepLink?.opensRemoteWorkspace, true)
    }

    func testChatActions() async throws {
        let spec = JSONUISpec(root: "review", elements: [
            "review": .init(type: "Stack", children: ["title", "summary", "continue", "project"]),
            "title": .init(type: "Heading", props: ["text": "Build review"]),
            "summary": .init(type: "Text", props: ["text": "The build passed. Where should I run the tests?"]),
            "continue": .init(type: "Button", props: ["label": "Continue in this chat",
                "action": ["type": "send_message", "text": "Run the tests here."]]),
            "project": .init(type: "Button", props: ["label": "Start a project chat",
                "action": ["type": "send_message", "text": "Run the tests.", "projectId": .string(UUID().uuidString)]])
        ])
        XCTAssertTrue(spec.issues.isEmpty)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let view = NavigationStack {
            JSONUIRenderer(spec: spec)
                .environment(\.jsonUIChatHost, { _ in JSONUIChatDelivery("Current conversation") { _ in } })
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .navigationTitle("Agent")
                .navigationBarTitleDisplayMode(.inline)
        }
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(700))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Chat actions"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
