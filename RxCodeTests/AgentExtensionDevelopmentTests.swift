import ExtensionFoundation
import ExtensionKit
import ImageIO
import RxCodeCore
import RxCodeExtensionBuild
import RxCodeExtensionDistribution
import RxCodeExtensionSDK
import SwiftUI
import XCTest
@testable import RxCode

@MainActor
final class AgentExtensionDevelopmentTests: XCTestCase {
    private(set) var root: URL!
    private(set) var state: AppState!
    private let session = "extension-tool-test"

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
        state = nil
    }

    private func bindTurn(to workspace: URL) {
        let stream = UUID()
        var turn = SessionStreamState()
        turn.activeStreamId = stream
        turn.isStreaming = true
        state.sessionStates[session] = turn
        state.extensionDevelopmentWorkspaces[stream] = workspace
    }

    private func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> String {
        let result = try await state.ideHandleToolCall(
            name: "ide__\(tool)_extension", arguments: .object(arguments), sessionKey: session
        )
        return try XCTUnwrap(result["content"]?[0]?["text"]?.stringValue)
    }

    func testCreateUsesTurnWorktreeAndPreservesEditsOnRetry() async throws {
        let worktree = root.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: false)
        bindTurn(to: worktree)
        let arguments = ["name": JSONValue.string("case-converter")]
        let result = try await call("create", arguments)
        let source = worktree.appending(path: ".rxcode/extensions/case-converter/Extension.swift")
        XCTAssertTrue(result.contains("Extension.swift"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: ".rxcode").path))
        try "edited".write(to: source, atomically: true, encoding: .utf8)
        do {
            _ = try await call("create", arguments)
            XCTFail("Creating an existing extension should report the collision.")
        } catch {
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "edited")
        }
    }

    func testUnaffiliatedAndPlanTurnsCannotCreateExtensions() async throws {
        let arguments = ["name": JSONValue.string("unwanted")]
        do {
            _ = try await call("create", arguments)
            XCTFail("A missing chat workspace must be rejected.")
        } catch {}
        bindTurn(to: root)
        state.sessionStates[session]?.planMode = true
        do {
            _ = try await call("create", arguments)
            XCTFail("Plan mode must not write an extension.")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: ".rxcode").path))
    }

    func testExtensionNamesAndDirectoriesStayWithinWorktree() throws {
        for name in ["../external", "a/b", "", ".hidden", "Uppercase", String(repeating: "a", count: 49)] {
            XCTAssertThrowsError(try AgentExtensionBuilder.create(in: root, name: name), name)
        }
        let other = root.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root.appending(path: ".rxcode"), withDestinationURL: other)
        XCTAssertThrowsError(try AgentExtensionBuilder.create(in: root, name: "example"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), [])
    }

    func testTestingBeforeLoadRequiresReload() async throws {
        bindTurn(to: root)
        _ = try await call("create", ["name": .string("example")])
        do {
            _ = try await call("test", ["name": .string("example"), "input": .string("hello")])
            XCTFail("A test must invoke a loaded extension to return an answer.")
        } catch {
            XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("reload"), error.localizedDescription)
        }
    }

    func testToollessApprovalsDoNotReopenDismissedReconnectBanner() async throws {
        let catalog = ExtensionCatalogController.shared
        let provider = UUID().uuidString
        let live = WindowState()
        live.currentSessionId = session
        let banner = ThreadComposerBanner().environment(state!).environment(live).frame(width: 720)
        let host = NSHostingView(rootView: banner)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.close()
            catalog.recordTools([], for: provider, scope: nil, notify: false)
        }
        host.layoutSubtreeIfNeeded()
        let hiddenHeight = host.fittingSize.height
        let tool = IDETool(name: "render", description: "Render", visibility: .alwaysIDEOnly, inputSchema: .object([:]))
        catalog.recordTools([tool], for: provider, scope: root.path)
        let dismiss = try await button("Dismiss", in: window)
        XCTAssertGreaterThan(host.fittingSize.height, hiddenHeight)
        _ = dismiss.accessibilityPerformPress?()
        let dismissedRevision = catalog.toolRevision
        for _ in 0..<2 {
            await catalog.refreshToolAvailability("usage-only")
            catalog.recordTools([], for: "usage-only", scope: nil)
            catalog.recordTools([tool], for: provider, scope: root.path)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while host.fittingSize.height > hiddenHeight, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(catalog.toolRevision, dismissedRevision)
        XCTAssertEqual(host.fittingSize.height, hiddenHeight)

        catalog.recordTools([], for: provider, scope: nil)
        catalog.recordTools([], for: provider, scope: nil)
        XCTAssertEqual(catalog.toolRevision, dismissedRevision + 1)
        _ = try await button("Reconnect", in: window)
        catalog.recordTools([tool], for: provider, scope: root.path)
        XCTAssertEqual(catalog.toolRevision, dismissedRevision + 2)
    }

    func testToolBaselineIgnoresOrderingButDetectsSchemaAndScopeChanges() {
        let catalog = ExtensionCatalogController()
        let first = IDETool(name: "first", description: "First", visibility: .alwaysIDEOnly, inputSchema: .object([:]))
        let second = IDETool(name: "second", description: "Second", visibility: .alwaysIDEOnly, inputSchema: .object([:]))
        catalog.recordTools([first, second], for: "provider", scope: root.path, notify: false)
        catalog.recordTools([second, first], for: "provider", scope: root.path)
        XCTAssertEqual(catalog.toolRevision, 0)

        let changed = IDETool(name: "first", description: "First", visibility: .alwaysIDEOnly,
                              inputSchema: .object(["type": .string("object")]))
        catalog.recordTools([changed, second], for: "provider", scope: root.path)
        XCTAssertEqual(catalog.toolRevision, 1)
        catalog.recordTools([changed, second], for: "provider", scope: "*")
        XCTAssertEqual(catalog.toolRevision, 2)
    }

    func testEnablementSheetStaysInRequestingChatAndClearsWhenEnabled() async throws {
        bindTurn(to: root)
        let turn = try XCTUnwrap(state.sessionStates[session]?.activeStreamId)
        var observations = 0
        try await state.waitForExtensionEnablement(name: "example", sessionKey: session, turnID: turn) {
            XCTAssertEqual(self.state.extensionEnablementRequests.map(\.sessionKey), [self.session])
            XCTAssertEqual(self.state.extensionEnablementRequests.map(\.name), ["example"])
            observations += 1
            return observations == 2
        }
        XCTAssertTrue(state.extensionEnablementRequests.isEmpty)
    }

    func testCancellingEnablementEndsReload() async throws {
        bindTurn(to: root)
        let turn = try XCTUnwrap(state.sessionStates[session]?.activeStreamId)
        do {
            try await state.waitForExtensionEnablement(name: "example", sessionKey: session, turnID: turn) {
                self.state.extensionEnablementRequests.removeAll()
                return false
            }
            XCTFail("Dismissing the sheet should cancel the pending reload.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("cancelled enablement"))
        }
        XCTAssertTrue(state.extensionEnablementRequests.isEmpty)
    }

    func testStaleBuildCannotActivateOrReplaceAnotherWorktree() async throws {
        let identifier = try AgentExtensionBuilder.serviceIdentifier(in: root, name: "example")
        let other = root.appending(path: "other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        XCTAssertNotEqual(identifier, try AgentExtensionBuilder.serviceIdentifier(in: other, name: "example"))
        let container = root.appending(path: "Contributor.app")
        let contents = container.appending(path: "Contents/Extensions/Service.appex/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier,
            "EXAppExtensionAttributes": ["EXExtensionPointIdentifier": AppExtensionPoint.workspaceServices.id],
            "RxCodeDevelopmentGeneration": "previous"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        do {
            try await AgentExtensionRuntime.shared.reload(
                workspace: root, bundleIdentifier: identifier, container: container, generation: "replacement"
            ) { _ in XCTFail("A stale build must not request enablement.") }
            XCTFail("The runtime must reject a stale product before registering it.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("generation"), error.localizedDescription)
        }
    }

    func testPluginAPICompatibilityFlagsMismatchedAndUndeclaredVersions() {
        XCTAssertEqual(ExtensionPluginAPI.compatibility(of: "1.0", host: "1.0"), .compatible)
        XCTAssertEqual(ExtensionPluginAPI.compatibility(of: "main", host: "1.0"), .mismatch("main"))
        XCTAssertEqual(ExtensionPluginAPI.compatibility(of: nil, host: "main"), .undeclared)
        XCTAssertEqual(ExtensionPluginAPI.compatibility(of: "  ", host: "main"), .undeclared)
        XCTAssertNil(ExtensionPluginAPI.warning(for: .compatible))
        XCTAssertNotNil(ExtensionPluginAPI.warning(for: .mismatch("0.9")))
        #if DEBUG
        XCTAssertEqual(ExtensionPluginAPI.version, ExtensionPluginAPI.v2Enabled ? "2.1" : "main")
        XCTAssertEqual(ExtensionPluginAPI.compatibility(of: "2.0", host: "2.1"), .compatible)
        XCTAssertEqual(ExtensionPluginAPI.compatibility(of: "2.1", host: "2.0"), .mismatch("2.1"))
        #else
        XCTAssertEqual(ExtensionPluginAPI.version, "1.0")
        #endif
    }

    func testCreateScaffoldsReadmeAndPackagesValidatedIcon() throws {
        _ = try AgentExtensionBuilder.create(in: root, name: "example")
        let folder = root.appending(path: ".rxcode/extensions/example")
        let readme = try String(contentsOf: folder.appending(path: "README.md"), encoding: .utf8)
        XCTAssertTrue(readme.hasPrefix("# example"))
        var resources = try AgentExtensionBuilder.resources(in: root, name: "example")
        XCTAssertEqual(resources.readme.flatMap { String(data: $0, encoding: .utf8) }, readme)
        XCTAssertNil(resources.icon)

        try Data("not a png".utf8).write(to: folder.appending(path: "icon.png"))
        XCTAssertThrowsError(try AgentExtensionBuilder.resources(in: root, name: "example"))

        let png = try XCTUnwrap(Self.png(pixels: 48))
        try png.write(to: folder.appending(path: "icon.png"))
        resources = try AgentExtensionBuilder.resources(in: root, name: "example")
        XCTAssertEqual(resources.icon, png)
        let icns = try XCTUnwrap(AgentExtensionBuilder.icns(fromPNG: png))
        XCTAssertEqual(icns.prefix(4), Data("icns".utf8))
        XCTAssertEqual(icns.count, Int(icns[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
    }

    #if DEBUG
    func testManifestScaffoldMatchesTheDebugHostAPI() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "RxCodeExtensionAPI2")
        defaults.set(true, forKey: "RxCodeExtensionAPI2")
        defer { defaults.set(previous, forKey: "RxCodeExtensionAPI2") }
        let url = try AgentExtensionBuilder.create(in: root, name: "manifest-example")
        let manifest = try JSONDecoder().decode(ExtensionManifest.self, from:
            Data(contentsOf: url.deletingLastPathComponent().appending(path: "extension.json")))
        try manifest.validate(supportedAPI: ExtensionPluginAPI.version)
        XCTAssertEqual(manifest.id, "app.rxlab.extensions.manifest-example")
        XCTAssertEqual(Set(manifest.effectivePermissions.map(\.id)), [.projectRead, .storage])
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("ExtensionService.configuration"))
    }
    #endif

    func testAdHocIdentityNeedsNoCertificate() async throws {
        let identity = try await AgentExtensionBuilder.resolveSigningIdentity(in: root, name: "adhoc", requested: "-")
        XCTAssertEqual(identity, "-")
    }

    func testDevelopmentIdentifiersResolveToTheirInstalledContainer() throws {
        let identifier = try AgentExtensionBuilder.serviceIdentifier(in: root, name: "example")
        let container = try XCTUnwrap(AgentExtensionBuilder.developmentContainer(forServiceIdentifier: identifier))
        XCTAssertEqual(container.lastPathComponent, "example.app")
        XCTAssertEqual(container.deletingLastPathComponent().lastPathComponent, String(identifier.dropLast(".service".count)))
        XCTAssertNil(AgentExtensionBuilder.developmentContainer(forServiceIdentifier: "com.example.app.service"))
        XCTAssertNil(AgentExtensionBuilder.developmentContainer(
            forServiceIdentifier: identifier.replacingOccurrences(of: ".example.service", with: ".../x.service")))
    }

    private static func png(pixels: Int) -> Data? {
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 0.4, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private func makeBuild(_ name: String) throws -> (id: String, app: URL) {
        let id = try AgentExtensionBuilder.serviceIdentifier(in: root, name: name)
        let app = try XCTUnwrap(AgentExtensionBuilder.developmentContainer(forServiceIdentifier: id))
        let service = app.appending(path: "Contents/Extensions/Service.appex")
        for (url, identifier) in [(app, String(id.dropLast(".service".count))), (service, id)] {
            let contents = url.appending(path: "Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": "1.0",
                         "CFBundlePackageType": url == app ? "APPL" : "XPC!",
                         ExtensionPluginAPI.infoPlistKey: ExtensionPluginAPI.version]
            try PropertyListEncoder().encode(plist).write(to: contents.appending(path: "Info.plist"))
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        return (id, app)
    }

    func testUnapprovedBuildCanBeRemovedWithoutDeletingSource() async throws {
        let source = try AgentExtensionBuilder.create(in: root, name: "hello-world")
        let build = try makeBuild("hello-world")
        let list = InstalledExtensionMetadata.inventory(enabled: [:], managed: [])
        let item = try XCTUnwrap(list.first { $0.id == build.id })
        let removal = try XCTUnwrap(ExtensionRemoval(item))
        try await removal.uninstall()
        XCTAssertFalse(FileManager.default.fileExists(atPath: build.app.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let stale = InstalledExtensionMetadata.inventory(enabled: [build.id: item.name], managed: [])
        XCTAssertFalse(stale.contains { $0.id == build.id })
    }

    func testInventoryDeduplicatesAndRejectsRedirectedBuilds() throws {
        let build = try makeBuild("local-example")
        let list = InstalledExtensionMetadata.inventory(enabled: [build.id: "Local"], managed: [])
        XCTAssertEqual(list.filter { $0.id == build.id }.count, 1)
        XCTAssertFalse(InstalledExtensionMetadata.inventory(enabled: [:], managed: [build.id]).contains { $0.id == build.id })
        let other = root.appending(path: "other.app")
        try FileManager.default.moveItem(at: build.app, to: other)
        try FileManager.default.createSymbolicLink(at: build.app, withDestinationURL: other)
        XCTAssertNil(InstalledExtensionMetadata.developmentBuild(build.id))
        XCTAssertNil(InstalledExtensionMetadata.developmentBuild("com.example.external.service"))
    }

    func testLocalPauseSurvivesRuntimeRecreation() async throws {
        let build = try makeBuild("pause-test")
        let runtime = AgentExtensionRuntime.shared
        defer { runtime.forgetDevelopmentBuild(build.id) }
        try await runtime.setDevelopmentEnabled(false, identifier: build.id, state: state)
        XCTAssertTrue(AgentExtensionRuntime().pausedDevelopment.contains(build.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: build.app.path))
        try await runtime.setDevelopmentEnabled(true, identifier: build.id, state: state)
        XCTAssertFalse(AgentExtensionRuntime().pausedDevelopment.contains(build.id))
    }

    #if DEBUG
    func testEmbeddedAIUsageRoundTrip() async throws {
        // Run with the AI Usage service embedded in an isolated signed XCTest host.
        let container = Bundle.main.bundleURL
        let service = container.appending(path: "Contents/Extensions/Service.appex")
        guard let bundle = Bundle(url: service), let id = bundle.bundleIdentifier,
              let generation = bundle.object(forInfoDictionaryKey: "RxCodeDevelopmentGeneration") as? String else {
            throw XCTSkip("Requires an isolated host with the AI Usage test extension.")
        }
        let integration = UsageIntegration(pluginID: "ai-usage", title: "AI usage")
        state.usageDashboard.integrations = [integration]
        let runtime = AgentExtensionRuntime.shared
        defer { runtime.closeSessions(bundleIdentifier: id) }
        try await runtime.reload(workspace: root, bundleIdentifier: id, container: container, generation: generation,
                                 usesManifest: true, appState: state) { _ in
            throw ExtensionBuildError("The embedded test service was not enabled.")
        }
        let echo = try await runtime.test(workspace: root, bundleIdentifier: id, input: "usage-check")
        XCTAssertEqual(echo, "usage-check")
        let snapshot = try await runtime.fetchUsage(integration, bundleIdentifier: id, workspace: root, appState: state)
        XCTAssertEqual(snapshot.id, integration.id)
        XCTAssertTrue(snapshot.metrics.contains { $0.id == "tokens" })
    }

    func testBundledUsageSeedAndStaleBriefingAction() async throws {
        let catalog = ExtensionCatalogController.shared
        let resources = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "BundledExtensions")
        let bundled = BundledUsageExtensions(directory: resources)
        for pluginID in AppState.usagePluginIDs {
            let (_, envelope) = try XCTUnwrap(bundled.archivedRelease(for: pluginID))
            try envelope.verifySignature(keys: ExtensionTrust.debugKeys)
        }
        let (_, usage) = try XCTUnwrap(bundled.archivedRelease(for: "ai-usage"))
        let store = try ExtensionRevocationStore(file: root.appending(path: "policy"), publicKey: ExtensionTrust.debugRevocationKey)
        let installer = ExtensionCatalogService(support: AppSupport.bundleScopedURL, keys: ExtensionTrust.debugKeys,
            revocations: store, catalog: FlowcyExtensionCatalog(testBaseURL: URL(string: "http://127.0.0.1")!),
            activate: { _ in }, deactivate: { _ in }, blocked: { _ in })
        let beforeSeed = catalog.available
        let seeded = try await installer.seedUsageProvider("ai-usage", from: bundled, explicit: true)
        XCTAssertEqual(seeded?.envelope, usage)
        try await catalog.loadInstalledMetadata()
        XCTAssertEqual(catalog.available, beforeSeed, "Offline seeds must not change Marketplace results")
        let integration = UsageIntegration(pluginID: "ai-usage", title: "AI usage")
        state.usagePlugins.extensionStatuses[integration.id] = .enable
        XCTAssertNil(state.usageExtensionStatus(for: integration))
        try await installer.setEnabled(false, id: usage.id)
        try await catalog.loadInstalledMetadata()
        XCTAssertEqual(state.usageExtensionStatus(for: integration), .enable)
        try await installer.setEnabled(true, id: usage.id)
        try await catalog.loadInstalledMetadata()
        XCTAssertNil(state.usageExtensionStatus(for: integration))
        state.usagePlugins.extensionStatuses[integration.id] = .permissions
        XCTAssertEqual(state.usageExtensionStatus(for: integration), .permissions)
        if ProcessInfo.processInfo.environment["RXCODE_USAGE_TEST_CATALOG"] != nil {
            try await catalog.refresh()
            let expected = Set(AppState.usagePluginIDs.map(BundledUsageExtensions.releaseID))
            XCTAssertEqual(Set(catalog.available.map(\.id)), expected)
            XCTAssertNotNil(catalog.available.first { $0.id == usage.id }?.signatureVerification?.publisher)
        }
        for marketplace in [true, false] {
            let view = ExtensionsSettingsTab(enabledIdentities: [usage.id + ".service": "AI usage"], marketplace: marketplace)
                .environment(state).appThemeForeground()
                .frame(width: 720, height: 620).background(ClaudeTheme.background)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Settings"
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            defer { window.close() }
            try await capture(window, name: marketplace ? "Usage Marketplace" : "Usage Installed")
        }
        try await installer.uninstall(id: usage.id)
        try await catalog.loadInstalledMetadata()
    }
    #endif

    func testExtensionsSettingsDisplaysUnapprovedBuilds() async throws {
        let build = try makeBuild("hello-world")
        let reminder = try makeBuild("reminder-review")
        let usage = try makeBuild("usage-migration-probe")
        let previousTheme = ThemeStore.shared.current
        ThemeStore.shared.current = .claude
        defer { ThemeStore.shared.current = previousTheme }
        let rootView = ExtensionsSettingsTab(enabledIdentities: [reminder.id: "Reminder Review", usage.id: "Usage Migration Probe"])
            .environment(state).appThemeForeground()
            .frame(width: 700, height: 600).background(ClaudeTheme.background)
        let window = NSWindow(contentViewController: NSHostingController(rootView: rootView))
        window.title = "Settings"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.center()
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        try await capture(window, name: "Extensions")
        let review = try await button("extension.review." + build.id, in: window)
        XCTAssertNil(findButton("extension.approvals.toggle", in: window))
        XCTAssertNil(findButton("macOS Approvals", in: window))
        XCTAssertTrue(review.accessibilityPerformPress?() == true)
        try await capture(window, name: "Inline macOS Approvals")
        XCTAssertNil(window.attachedSheet)
        let done = try await button("extension.approvals.done", in: window)
        func containsBrowser(_ view: NSView) -> Bool {
            view.nextResponder is EXAppExtensionBrowserViewController || view.subviews.contains(where: containsBrowser)
        }
        XCTAssertTrue(containsBrowser(try XCTUnwrap(window.contentView)))
        XCTAssertTrue(done.accessibilityPerformPress?() == true)
        _ = try await button("extension.review." + build.id, in: window)
        let detail = try await button("extension.detail." + build.id, in: window)
        XCTAssertTrue(detail.accessibilityPerformPress?() == true)
        _ = try await button("Done", in: window, sheet: true)
        try await capture(XCTUnwrap(window.attachedSheet), name: "Extension details")
        try await choose("Done", in: window)
        let uninstall = try await button("extension.uninstall." + build.id, in: window)
        XCTAssertTrue(uninstall.accessibilityPerformPress?() == true)
        try await choose("Cancel", in: window)
        XCTAssertTrue(FileManager.default.fileExists(atPath: build.app.path))
        let retry = try await button("extension.uninstall." + build.id, in: window)
        XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        try await choose("Uninstall", in: window)
        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: build.app.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: build.app.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: reminder.app.path))
    }

    func choose(_ title: String, in window: NSWindow) async throws {
        let element = try await button(title, in: window, sheet: true)
        if let native = element as? NSButton ?? element.accessibilityParent?() as? NSButton {
            native.performClick(nil)
        } else {
            // Native alerts can return false after handling the press. Check dismissal and the file outcome.
            _ = element.accessibilityPerformPress?()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while window.attachedSheet != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(window.attachedSheet)
    }

    private func findButton(_ name: String, in window: NSWindow, sheet: Bool = false) -> AnyObject? {
        var elements: [AnyObject] = (sheet ? window.attachedSheet : window).map { [$0] } ?? []
        while let element = elements.popLast() {
            if element.accessibilityIdentifier?() == name ||
                ((element.accessibilityRole?() == .button || element.accessibilityRole?() == .radioButton) &&
                    (element.accessibilityLabel?() == name || element.accessibilityTitle?() == name)) {
                return element
            }
            if let children = element.accessibilityChildren?() {
                elements.append(contentsOf: children.map { $0 as AnyObject })
            }
        }
        return nil
    }

    func button(_ name: String, in window: NSWindow, sheet: Bool = false) async throws -> AnyObject {
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let match = findButton(name, in: window, sheet: sheet) { return match }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(findButton(name, in: window, sheet: sheet), "Missing button \(name)")
    }

    func capture(_ window: NSWindow, name: String, contentOnly: Bool = false) async throws {
        try await Task.sleep(for: .milliseconds(450))
        let content = try XCTUnwrap(window.contentView)
        let view = contentOnly ? content : content.superview ?? content
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
