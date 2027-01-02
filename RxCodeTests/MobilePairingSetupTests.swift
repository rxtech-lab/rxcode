import AppKit
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class MobilePairingSetupTests: XCTestCase {
    private let server = SavedRelayServer(name: "Home", url: "wss://home.example.com")
    private let presets = RelayPresetCatalog.bundledPresets

    private func fixture() -> MobileSyncService {
        let sync = MobileSyncService()
        sync.pairedDevices = []
        sync.savedRelayServers = []
        return sync
    }

    func testFirstPairAlwaysGuidedAndLaterPairRequiresLiveServerForShortcut() {
        let sync = fixture()
        func setup() -> MobilePairingSetup { MobilePairingSetup(sync: sync, presets: presets) }
        XCTAssertEqual(setup().step, .server)
        XCTAssertEqual(setup().selection.source, .hosted("rxlab-hosted"))
        let other = SavedRelayServer(name: "Other", url: "wss://other.example.com", isEnabled: false)
        sync.savedRelayServers = [other, server]
        sync.relayConnectionStates = [other.id: .connected, server.id: .connected]
        XCTAssertEqual(setup().step, .server)
        XCTAssertEqual(setup().selection.source, .saved(server.id))
        sync.pairedDevices = [PairedDevice(pubkeyHex: "fixture", displayName: "Phone", platform: "iOS", pairedAt: .now)]
        XCTAssertEqual(setup().step, .scan)
        sync.relayConnectionStates[server.id] = .disconnected
        XCTAssertEqual(setup().step, .server)
        sync.savedRelayServers = []
        XCTAssertEqual(setup().step, .server)
    }

    func testCustomAndHostedChoicesReuseDisabledServer() throws {
        let preset = try XCTUnwrap(presets.first)
        let saved = SavedRelayServer(name: "Saved", url: preset.url + "/", isEnabled: false)
        var selection = RelaySelection(presets: presets)
        func resolve() -> SavedRelayServer? { selection.server(presets: presets, saved: [saved]) }
        XCTAssertEqual(resolve(), saved)
        selection.source = .custom
        selection.name = " Home "
        selection.address = "https://example.com"
        XCTAssertNil(resolve())
        selection.address = " \(preset.url) "
        XCTAssertEqual(resolve(), saved)
        selection.address = " ws://localhost:8787 "
        XCTAssertEqual(resolve()?.name, "Home")
        XCTAssertEqual(resolve()?.url, "ws://localhost:8787")
    }

    func testUnreachablePhoneIsNotSaved() async {
        let sync = fixture()
        sync.savedRelayServers = [server]
        _ = sync.beginPairing(viaServer: server)
        sync.pendingPairing = PairRequestPayload(mobilePubkeyHex: "fixture", displayName: "My phone",
                                                 platform: "iOS", appVersion: "1")
        do {
            try await sync.acceptPendingPairing()
            XCTFail("An offline server should not complete pairing")
        } catch {
            XCTAssertTrue(sync.pairedDevices.isEmpty)
        }
        sync.cancelPairing()
    }

    func testRuntimeSSHSetup() async throws {
        let host = NSHostingView(rootView: NavigationStack {
            RuntimeSSHSetup { _, _ in AnyView(EmptyView()) }
        }.frame(width: 620, height: 540))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await capture(host, "Runtime SSH setup")
    }

    func testRuntimeSSHTerminalFitsInsideItsWindowWhenResized() async throws {
        var disconnects = 0
        // Keep a local PTY open with a predictable prompt, without contacting a server.
        let window = RuntimeTerminalWindow.open(
            machine: "Build Server", executable: "/bin/sh",
            arguments: ["-c", "printf 'dev@build-server:~$ '; read -r line"]
        ) { disconnects += 1 }
        defer { if window.isVisible { window.close() } }
        XCTAssertFalse(window.isSheet)
        XCTAssertFalse(window.isRestorable)
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertTrue(window.title.contains("Build Server"))
        let content = try XCTUnwrap(window.contentView)
        let frame = try XCTUnwrap(content.superview)
        XCTAssertEqual(content.bounds.size, NSSize(width: 900, height: 600))
        for size in [content.bounds.size, NSSize(width: 600, height: 400)] {
            window.setContentSize(size)
            try await capture(frame, "SSH terminal \(Int(size.width))")
            XCTAssertEqual(window.contentMinSize, NSSize(width: 600, height: 400))
            XCTAssertEqual(content.bounds.size, size)
            let terminal = try XCTUnwrap(window.firstResponder as? NSView)
            XCTAssertEqual(terminal.convert(terminal.bounds, to: content), content.bounds.insetBy(dx: 16, dy: 16))
            XCTAssertEqual(disconnects, 0)
        }
        window.close()
        XCTAssertEqual(disconnects, 1)
    }

    func testRuntimeSSHTerminalDisconnectsOnceWhenSSHExitsBeforeClose() async throws {
        var disconnects = 0
        let window = RuntimeTerminalWindow.open(machine: "Local", arguments: ["-V"]) { disconnects += 1 }
        defer { if window.isVisible { window.close() } }
        for _ in 0..<100 where disconnects == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(disconnects, 1)
        window.close()
        XCTAssertEqual(disconnects, 1)
    }

    func testSettingsBeforeAndAfterPairing() async throws {
        let sync = fixture()
        let host = NSHostingView(rootView: MobileSettingsTab(sync: sync, catalog: RelayPresetCatalog())
            .frame(width: 620, height: 540).background(ClaudeTheme.background))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await capture(host, "Mobile settings")
        sync.savedRelayServers = [server]
        sync.relayConnectionStates[server.id] = .connected
        sync.pairedDevices = [PairedDevice(pubkeyHex: "fixture", displayName: "My phone", platform: "iOS",
                                           pairedAt: .now, lastSeen: .now, relayURL: server.url, onlineState: .online)]
        try await capture(host, "Paired settings")
    }

    func testWalkthroughWaitsForConnectionAndReplacesCodeOnReconnect() async throws {
        let sync = fixture()
        let catalog = RelayPresetCatalog()
        let first = NSHostingView(rootView: PairingSheet(sync: sync, catalog: catalog).background(ClaudeTheme.background))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = first
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await capture(first, "Choose server")

        // Supply the saved connection without starting a network client or writing defaults.
        sync.savedRelayServers = [server]
        sync.relayConnectionStates[server.id] = .connected
        let setup = MobilePairingSetup(sync: sync, presets: catalog.presets)
        let host = NSHostingView(rootView: PairingSheet(sync: sync, catalog: catalog, setup: setup)
            .background(ClaudeTheme.background))
        window.contentView = host
        setup.connect(sync: sync, presets: catalog.presets)
        XCTAssertEqual(setup.step, .preferences)
        try await capture(host, "Connection settings")
        XCTAssertNil(sync.pairingToken)
        setup.step = .scan
        try await capture(host, "Scan code")
        let token = try XCTUnwrap(sync.pairingToken)
        XCTAssertEqual(token.relayURL, server.url)
        sync.relayConnectionStates[server.id] = .disconnected
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(sync.pairingToken)
        sync.relayConnectionStates[server.id] = .connected
        try await Task.sleep(for: .milliseconds(300))
        let replacement = try XCTUnwrap(sync.pairingToken)
        XCTAssertNotEqual(replacement, token)
        sync.pendingPairing = PairRequestPayload(mobilePubkeyHex: "fixture", displayName: "My phone",
                                                 platform: "iOS", appVersion: "1")
        try await capture(host, "Confirm device")
        sync.cancelPairing()
        XCTAssertNil(sync.pendingPairing)
    }

    private func capture(_ view: NSView, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(350))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
import AVKit
import SwiftUI
import RxCodeChatKit
import RxCodeCore
import XCTest

final class FixtureRegionProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "relay.example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"ok":true,"region":"United States"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@testable import RxCode
import RxCodeSync
import AppKit

@MainActor final class RelayVideoCaptureD6: XCTestCase {
    func testPreview() async throws {
        UserDefaults.standard.setVolatileDomain(["rxcode.executionMachines.v1": Data("[]".utf8)], forName: UserDefaults.argumentDomain)
        URLProtocol.registerClass(FixtureRegionProtocol.self)
        defer { URLProtocol.unregisterClass(FixtureRegionProtocol.self) }
        let sync = MobileSyncService()
        let server = SavedRelayServer(name: "Studio Relay", url: "wss://relay.example.com")
        sync.savedRelayServers = [server]
        sync.relayConnectionStates[server.id] = .connected
        sync.pairedDevices = [PairedDevice(pubkeyHex: "fixture", displayName: "My phone", platform: "iOS",
                                           pairedAt: .now, lastSeen: .now, relayURL: server.url, onlineState: .online)]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 680),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Mobile Settings"
        window.contentView = NSHostingView(rootView: MobileSettingsTab(sync: sync, catalog: RelayPresetCatalog())
            .frame(width: 720, height: 680).background(ClaudeTheme.background).environment(\.scenePhase, .active))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let url = URL(fileURLWithPath: "/var/folders/nl/1v37kk9x6cs3mjzb5pq9ght00000gn/T/rxcode-scratch-99C4988C-41DE-4FB5-A2D6-2CEFF0706675/TestPattern.mp4")
        window.title = "File Preview"
        window.contentView = NSHostingView(rootView: FileInspectorView(filePath: url.path, fileName: url.lastPathComponent,
            onClose: {}) { FilePreviewTitle(fileName: url.lastPathComponent) }.frame(width: 900, height: 595).environment(AppState(startBackgroundServices: false)).environment(WindowState()))
        window.setContentSize(NSSize(width: 900, height: 595))
        try await capture(window, name: "video")
        func locate(_ view: NSView) -> AVPlayerView? {
            if let player = view as? AVPlayerView { return player }
            for child in view.subviews { if let player = locate(child) { return player } }
            return nil
        }
        let player = try XCTUnwrap(locate(try XCTUnwrap(window.contentView)))
        let capture = PreviewCapture()
        capture.view = player
        XCTAssertEqual(player.player?.currentItem?.status, .readyToPlay)
        let frame = await capture.snapshot(for: url)
        XCTAssertNotNil(frame.image)
        player.player?.play()
        try await Task.sleep(for: .milliseconds(430))
        player.player?.pause()
        XCTAssertGreaterThan(player.player?.currentTime().seconds ?? 0, 0)

    }
    func capture(_ window: NSWindow, name: String) async throws {
        try await Task.sleep(for: .seconds(2))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", "/Users/qiweili/Desktop/rxlab/RxCode/output/relay-video-d6e225b6/mac-integrated-\(name).png"]
        try process.run()
        process.waitUntilExit()
        let view = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/var/folders/nl/1v37kk9x6cs3mjzb5pq9ght00000gn/T/rxcode-scratch-99C4988C-41DE-4FB5-A2D6-2CEFF0706675/fallback-\(name).png"))
    }
}
