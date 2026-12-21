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

extension AgentExtensionDevelopmentTests {
    #if DEBUG
    func testSignedUsageUpgradeFromDebugSeed() async throws {
        guard let path = ProcessInfo.processInfo.environment["RXCODE_USAGE_UPGRADE_FIXTURE"] else {
            throw XCTSkip("Requires an older bundled install, the signed ZIP and its catalog entry.")
        }
        let directory = URL(filePath: path)
        let release = try JSONDecoder().decode(CatalogExtensionRelease.self, from: Data(contentsOf: directory.appending(path: "release.json")))
        let target = root.appending(path: "Extensions").appending(component: release.id)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: directory.appending(path: "current"), to: target.appending(path: "current"))
        let pins = try XCTUnwrap(ExtensionProductionTrust.bundled)
        let policy = try ExtensionRevocationStore(file: root.appending(path: "revocations.json"), publicKey: pins.revocationKey)
        let service = ExtensionCatalogService(support: root, keys: ExtensionTrust.verificationKeys, revocations: policy,
            catalog: FlowcyExtensionCatalog(testBaseURL: directory), developerIDSignedKeys: ExtensionTrust.developerIDSignedKeys,
            catalogKeys: pins.keys, activate: { installed in
                let info = try Data(contentsOf: installed.container.appending(path: "Contents/Info.plist"))
                let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any])
                let generation = try XCTUnwrap(plist["RxCodeSourceDigest"] as? String)
                let point = "app.rxlab.flowcy.code.workspace"
                let checked = try AgentExtensionRuntime.validateBuild(container: installed.container,
                    bundleIdentifier: release.id + ".service", generation: generation, uiPoint: point,
                    servicePoint: point + "-service", distributed: true, requiresDeveloperID: true)
                XCTAssertFalse(checked.usesUIHost)
            }, deactivate: { _ in }, blocked: { _ in })
        let previous = try await service.verifiedForActivation(id: release.id)
        XCTAssertEqual(previous.source, .bundled)
        try await service.install(directory.appending(path: "release.zip"), envelope: release.envelope,
            source: .flowcy, explicit: true, reviewed: release.manifest)
        let updated = try await service.verifiedForActivation(id: release.id)
        XCTAssertEqual(updated.envelope, release.envelope)
        XCTAssertEqual(updated.source, .flowcy)
    }
    #endif

    func testPublishedRendererActivationAndInstallSheet() async throws {
        guard let path = ProcessInfo.processInfo.environment["RXCODE_RENDER_FIXTURE"] else {
            throw XCTSkip("Requires the signed MotionSwift 1.5.1 fixture.")
        }
        let directory = URL(filePath: path)
        let signature = try Data(contentsOf: directory.appending(path: "signature.json"))
        let envelope = try JSONDecoder().decode(ExtensionReleaseEnvelope.self, from: signature)
        let pins = try XCTUnwrap(ExtensionProductionTrust.bundled)
        let stage = root.appending(path: "stage")
        let manifest = try await Task.detached {
            let app = try ExtensionArchive.stage(directory.appending(path: "MotionSwift.zip"),
                in: stage, envelope: envelope, keys: pins.keys,
                revocations: nil, requiresDeveloperID: true)
            let info = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any])
            let generation = try XCTUnwrap(plist["RxCodeSourceDigest"] as? String)
            let point = "app.rxlab.flowcy.code.workspace"
            let checked = try AgentExtensionRuntime.validateBuild(container: app, bundleIdentifier: envelope.id + ".service",
                generation: generation, uiPoint: point, servicePoint: point + "-service", distributed: true, requiresDeveloperID: true)
            XCTAssertTrue(checked.usesUIHost)
            XCTAssertThrowsError(try AgentExtensionRuntime.validateBuild(container: app, bundleIdentifier: envelope.id + ".service",
                generation: generation, uiPoint: point, servicePoint: point + "-service", distributed: true, requiresDeveloperID: false))
            return try XCTUnwrap(checked.manifest)
        }.value
        XCTAssertTrue(manifest.isMotionSwiftRenderer)
        let first = root.appending(path: "first")
        let second = root.appending(path: "second")
        for url in [first, second] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let broker = try ExtensionBroker(manifest: manifest, projectRoot: first, bundleIdentifier: manifest.id, verifiedProvider: true)
        let tool = try XCTUnwrap(manifest.contributes.tools?.first)
        do {
            try await broker.authorizeTool(tool, workspace: second)
            XCTFail("Renderer broker crossed checkout boundaries")
        } catch ExtensionCallError.extensionBlocked {}

        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: signature) as? [String: Any])
        metadata["manifest"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest))
        metadata["name"] = manifest.name
        metadata["signatureFormat"] = envelope.format
        metadata["signatureVerification"] = ["publisher": "MotionSwift"]
        let release = try JSONDecoder().decode(CatalogExtensionRelease.self, from: JSONSerialization.data(withJSONObject: metadata))
        struct Host: View {
            let release: CatalogExtensionRelease
            @State private var showing = false

            var body: some View {
                Color.clear.frame(width: 760, height: 640)
                    .onAppear { showing = true }
                    .sheet(isPresented: $showing) { ExtensionInstallSheet(item: release, updating: false) }
            }
        }
        let host = Host(release: release).environment(state).appThemeForeground()
        let window = NSWindow(contentViewController: NSHostingController(rootView: host))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        try await Task.sleep(for: .milliseconds(450))
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await capture(sheet, name: "MotionSwift Install")
        let install = try await button("extension.install.confirm", in: window, sheet: true)
        XCTAssertTrue(install.isAccessibilityEnabled?() == true)
        for (title, enabled) in [("One Project", false), ("All Projects", true)] {
            let segment = try await button(title, in: window, sheet: true)
            _ = segment.accessibilityPerformPress?()
            try await Task.sleep(for: .milliseconds(150))
            let confirm = try await button("extension.install.confirm", in: window, sheet: true)
            XCTAssertEqual(confirm.isAccessibilityEnabled?(), enabled)
        }
        try await choose("Cancel", in: window)
        let progress = ExtensionInstallProgress(name: release.name, version: release.version, icon: nil, status: "Verifying…")
            .frame(width: 540, height: 460)
        window.contentViewController = NSHostingController(rootView: progress)
        try await capture(window, name: "MotionSwift Verification", contentOnly: true)
    }

    func testVerifiedExtensionDetailsStayResponsiveWhenWindowsChange() async throws {
        struct Host: View {
            let item: InstalledExtensionMetadata
            let state: AppState
            @State private var showing = false

            var body: some View {
                Color.clear.frame(width: 780, height: 680)
                    .onAppear { showing = true }
                    .sheet(isPresented: $showing) { ExtensionDetailSheet(item: item, sceneState: state) }
            }
        }

        let source = try AgentExtensionBuilder.create(in: root, name: "project-notes")
        let manifest = try JSONDecoder().decode(ExtensionManifest.self, from:
            Data(contentsOf: source.deletingLastPathComponent().appending(path: "extension.json")))
        let item = InstalledExtensionMetadata(
            bundleIdentifier: manifest.id + ".service", name: "Project Notes", version: manifest.version,
            pluginAPIVersion: ExtensionPluginAPI.version, readme: "## Project Notes\n\nKeep notes for each project.",
            readmeBaseURL: nil, icon: .none, containerURL: nil, isDevelopment: false, manifest: manifest,
            verification: .init(keyId: "test-active", fingerprint: "test", sha256: "test", blocked: false, source: "test")
        )
        let project = Project(name: "Notes", path: root.path, gitHubRepo: nil)
        state.projects = [project]
        let live = WindowState()
        live.selectedProject = project
        state.registerLiveWindow(live)
        let host = Host(item: item, state: state).appThemeForeground()
        let window = NSWindow(contentViewController: NSHostingController(rootView: host))
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        _ = try await button("Done", in: window, sheet: true)
        let other = WindowState()
        state.registerLiveWindow(other)
        try await capture(XCTUnwrap(window.attachedSheet), name: "Verified extension details")
        try await choose("Done", in: window)
    }
}
