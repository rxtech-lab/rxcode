import CryptoKit
import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import XCTest
import SwiftUI
import Testing
import ViewInspector
@testable import RxCode

@MainActor
struct FlowcySetupLinkTests {
    private let key = String(repeating: "a1", count: 32)
    private let request = UUID()

    private func link(_ text: String) -> FlowcySetupLink? { URL(string: text).flatMap(FlowcySetupLink.init) }

    @Test func readsWorkspacePairingLink() throws {
        let setup = try #require(link("flowcy://setup/runtime?request=\(request.uuidString.lowercased())&client=\(key)"))
        #expect(setup.destination == .runtime(request: request, client: key, server: nil))
        #expect(link("rxcode://setup/runtime?request=\(request)&client=\(key)") == nil)
        #expect(link("flowcy://setup/runtime?request=\(request)&client=\(key)&client=\(key)") == nil)
        #expect(link("flowcy://other@setup/runtime?request=\(request)&client=\(key)") == nil)
    }

    @Test func pairedLinuxLinkRequiresAnExplicitChoice() async throws {
        let url = "flowcy://setup/paired-linux?request=\(request)&client=\(key)"
        #expect(link(url)?.destination == .pairedLinux(request: request, client: key))
        #expect(link(url + "&machine=\(key)") == nil)
        #expect(link(url + "&host=server") == nil)
        #expect(link(url + "&client=\(key)") == nil)
        let machine = RemoteAgents.Machine(id: "linux", name: "Build server", isConnected: true)
        var received: RemoteAgents.Machine?
        let linker = BrowserLinker(client: key, read: { .init(clientKey: key, browser: "Safari", answered: false) }) {
            received = $0
            return $0?.name ?? "Mac"
        }
        await linker.check()
        #expect(received == nil)
        await linker.connect(to: machine)
        #expect(received == machine)
        #expect(linker.phase == .done(computer: machine.name))
    }

    @Test func handlesEveryWebSetupDestination() throws {
        let base = "flowcy://setup/linux?request=\(request)&client=\(key)&host=203.0.113.7&user=root&auth=key"
        #expect(link(base + "&port=2222")?.destination == .runtime(request: request, client: key,
            server: .init(host: "203.0.113.7", user: "root", port: "2222", useKey: true)))
        #expect(link(base + "&port=65536") == nil)
        #expect(link(base + "&password=unsafe") == nil)
        #expect(link(base.replacingOccurrences(of: "root", with: "-option")) == nil)
        let agents = try #require(link("flowcy://setup/agents?q=Claude%20Code"))
        #expect(agents.destination == .agents && agents.query == "Claude Code")
        let mcp = try #require(link("flowcy://setup/mcp?q=notion&machine=\(key)"))
        #expect(mcp.destination == .mcp && mcp.machine == key)
        #expect(link("flowcy://setup/skill")?.destination == .skills)
    }

    @Test(arguments: [
        "https://setup/agents", "flowcy://models/agents", "flowcy://setup/erase", "flowcy://setup/runtime",
        "flowcy://setup/runtime?request=nope&client=\(String(repeating: "a", count: 64))",
        "flowcy://setup/runtime?request=7C1F2A52-7B8B-4B39-9A37-0E1C1B4D2F11&client=ABC",
        "flowcy://setup/agents?machine=../../etc",
    ])
    func ignoresAnythingElse(_ text: String) { #expect(link(text) == nil) }

    @Test func onlyTheBrowserCanReadThePairingLink() throws {
        let browser = Curve25519.KeyAgreement.PrivateKey()
        let mac = DeviceIdentity(privateKey: .init())
        let client = browser.publicKey.rawRepresentation.hexString
        let envelope = try BrowserLinker.seal("https://code.rxlab.app/pair?token=x", for: client, identity: mac)
        #expect(envelope.v == 1 && envelope.to == client && envelope.from == mac.publicKeyHex)
        let body = try SessionCrypto.open(
            ciphertext: #require(envelope.ciphertextData), nonce: #require(envelope.nonceData),
            recipient: browser, sender: mac.publicKey)
        // The browser parses the body as JSON.
        #expect(try JSONDecoder().decode(String.self, from: body) == "https://code.rxlab.app/pair?token=x")
    }

    @Test func linksOnlyAfterTheUserChooses() async {
        var linked = false
        let linker = BrowserLinker(client: key, read: { .init(clientKey: key, browser: "Chrome on Windows", answered: false) }, link: { _ in
            linked = true
            return "My Mac"
        })
        await linker.connect()
        #expect(!linked)
        await linker.check()
        #expect(linker.phase == .choosing(browser: "Chrome on Windows") && !linked)
        await linker.connect()
        #expect(linker.phase == .done(computer: "My Mac") && linked)
    }

    @Test(arguments: [
        BrowserLinkRequest(clientKey: String(repeating: "b", count: 64), browser: "Chrome", answered: false),
        BrowserLinkRequest(clientKey: String(repeating: "a1", count: 32), browser: "Chrome", answered: true),
    ])
    func refusesAnotherBrowsersKeyOrAUsedLink(_ answer: BrowserLinkRequest) async {
        let linker = BrowserLinker(client: key, read: { answer }, link: { _ in
            Issue.record("Nothing may be paired")
            return ""
        })
        await linker.check()
        await linker.connect()
        guard case .failed = linker.phase else { Issue.record("Expected a failure"); return }
    }

    @Test func asksForSignInThenRequiresConsent() throws {
        let signedOut = BrowserLinkContent(phase: .checking, signedIn: false, computer: "My Mac")
        #expect(throws: Never.self) { try signedOut.inspect().find(button: "Sign In…") }
        #expect(throws: (any Error).self) { try signedOut.inspect().find(button: "Connect") }

        var approved = false
        let choosing = BrowserLinkContent(phase: .choosing(browser: "Safari"), signedIn: true, computer: "My Mac",
                                          connect: { approved = true })
        #expect(!approved)
        try choosing.inspect().find(button: "Connect").tap()
        #expect(approved)
    }
}

@MainActor
final class FlowcySetupPresentationTests: XCTestCase {
    func testWorkspaceClickReachesConsentSheet() throws {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        var received: FlowcySetupLink?
        let open = workspaceOpenURLAction(appState: state, windowState: WindowState(),
            openBrowserLink: { received = $0 }, openWebPage: { _ in XCTFail("Unexpected web navigation") })
        let key = String(repeating: "a1", count: 32)
        let id = UUID()
        open(try XCTUnwrap(URL(string: "flowcy://setup/runtime?request=\(id)&client=\(key)")))
        XCTAssertEqual(received?.destination, .runtime(request: id, client: key, server: nil))
        let types = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertTrue(types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("flowcy") == true })

        let consent = BrowserLinkContent(phase: .choosing(browser: "Safari · Mac"), signedIn: true, computer: "My Mac")
        try capture(consent, name: "Flowcy browser approval.png")
    }

    func testRuntimePickerStartsWithoutConsent() throws {
        let machines: [RemoteAgents.Machine] = [
            .init(id: "one", name: "Ubuntu build server", isConnected: true),
            .init(id: "two", name: "Debian workspace", isConnected: true),
            .init(id: "three", name: "Test server", isConnected: false),
        ]
        var connected: String?
        func picker(_ selection: String? = nil) -> PairedLinuxPicker {
            PairedLinuxPicker(browser: "Safari · Mac", machines: machines, refresh: {}, close: {},
                              connect: { connected = $0.id }, selection: selection)
        }
        XCTAssertTrue(try picker().inspect().find(button: "Allow and Connect").isDisabled())
        XCTAssertTrue(try picker("three").inspect().find(button: "Allow and Connect").isDisabled())
        XCTAssertNil(connected)
        try picker("two").inspect().find(button: "Allow and Connect").tap()
        XCTAssertEqual(connected, "two")
        try capture(picker(), name: "Linux runtime picker.png")
        try capture(picker("two"), name: "Selected Linux runtime.png")
    }

    private func capture(_ content: some View, name: String) throws {
        let host = NSHostingView(rootView: content.background(Color(nsColor: .windowBackgroundColor)).environment(\.appearsActive, true))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
