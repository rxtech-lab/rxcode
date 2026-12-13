import Foundation
import RxAgentClients
import RxCodeCore
import XCTest
@testable import RxCode

final class LegacyAgentConfigImporterTests: XCTestCase {
    private func makeSandbox() throws -> (dir: URL, store: ACPClientStore, stateFile: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ACPClientStore(
            file: dir.appendingPathComponent("clients.json"),
            service: "test.importer.\(UUID().uuidString)"
        )
        let stateFile = dir.appendingPathComponent("migration-state.json")
        return (dir, store, stateFile)
    }

    func testSecretsInArgsEnvAndCommandsNeverAppearInImportedProfilesOrState() throws {
        let (dir, store, stateFile) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        let secretToken = "sk-test-super-secret-value-987654"
        let secretPassword = "my-secret-password-xyz"
        let secretURL = "https://user:\(secretPassword)@internal.example.com/acp"

        let legacySpecs = [
            ACPClientSpec(
                id: "opencode-legacy",
                registryId: "opencode",
                installedVersion: "1.2.0",
                displayName: "OpenCode",
                enabled: true,
                launch: .npx(
                    package: "opencode-ai@1.2.0",
                    args: ["acp", "--api-key", secretToken, "--mode=fast"],
                    env: [
                        "ANTHROPIC_API_KEY": secretToken,
                        "LANG": "en_US.UTF-8",
                        "CUSTOM_UNKNOWN_VAR": "should-not-copy",
                    ]
                ),
                extraEnv: [
                    "OPENAI_API_KEY": secretToken,
                    "NO_COLOR": "1",
                    "PROXY_WITH_CREDS": secretURL,
                ],
                extraArgs: ["--token=\(secretToken)", "--verbose"],
                authMethodId: "legacy-oauth-method"
            ),
            ACPClientSpec(
                id: "broken-custom",
                displayName: "Secret Custom",
                enabled: true,
                launch: .custom(command: secretURL, args: [], env: [:]),
                extraEnv: [:],
                extraArgs: []
            ),
        ]

        let importer = LegacyAgentConfigImporter(store: store, stateFile: stateFile)
        let result = try importer.importLegacyClients(legacySpecs)

        XCTAssertTrue(result.completed)
        XCTAssertEqual(result.importedCount, 2)
        XCTAssertEqual(result.incompleteClients.count, 2)

        // Verify persisted files contain ZERO secret values.
        let clientsRaw = try String(contentsOf: store.file, encoding: .utf8)
        let stateRaw = try String(contentsOf: stateFile, encoding: .utf8)
        for blob in [clientsRaw, stateRaw] {
            XCTAssertFalse(blob.contains(secretToken))
            XCTAssertFalse(blob.contains(secretPassword))
            XCTAssertFalse(blob.contains("should-not-copy"))
            XCTAssertFalse(blob.contains("legacy-oauth-method"))
        }

        let profiles = try store.load()
        let openCode = try XCTUnwrap(profiles.first { $0.id == "opencode-legacy" })
        XCTAssertTrue(openCode.enabled)
        XCTAssertNil(openCode.authMethodID)
        XCTAssertEqual(openCode.installation.environment, ["LANG": "en_US.UTF-8"])
        XCTAssertEqual(openCode.installation.extraEnvironment, ["NO_COLOR": "1"])
        XCTAssertEqual(openCode.installation.extraArguments, ["--verbose"])
        if case .npx(let pkg, let args) = openCode.installation.launch {
            XCTAssertEqual(pkg, "opencode-ai@1.2.0")
            XCTAssertEqual(args, ["acp", "--mode=fast"])
        } else {
            XCTFail("Expected npx launch")
        }

        // Incomplete custom client with secret command must be disabled and flagged.
        let broken = try XCTUnwrap(profiles.first { $0.id == "broken-custom" })
        XCTAssertFalse(broken.enabled)
        let brokenNotice = try XCTUnwrap(result.incompleteClients.first { $0.clientID == "broken-custom" })
        XCTAssertTrue(brokenNotice.requiresExecutableReentry)
    }

    func testImportPreservesDisabledAgentsNewerSDKProfilesAndIsIdempotent() throws {
        let (dir, store, stateFile) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Pre-seed a newer SDK profile for `gemini`.
        let newerSDKProfile = ACPClientProfile(
            installation: ACPInstallation(
                id: "gemini-sdk",
                registryID: "gemini",
                version: "2.0.0",
                name: "Gemini CLI (SDK)",
                launch: .npx(package: "@google/gemini-cli@2.0.0", args: ["acp"])
            ),
            enabled: true
        )
        try store.save([newerSDKProfile], replacing: [])

        let legacySpecs = [
            ACPClientSpec(
                id: "gemini-legacy",
                registryId: "gemini",
                installedVersion: "1.0.0",
                displayName: "Gemini Legacy",
                enabled: false,
                launch: .npx(package: "@google/gemini-cli@1.0.0", args: ["acp"])
            ),
            ACPClientSpec(
                id: "disabled-custom",
                displayName: "Disabled Tool",
                enabled: false,
                launch: .custom(command: "/bin/sh", args: ["-c", "true"])
            ),
            ACPClientSpec(
                id: "antigravity-acp",
                registryId: "antigravity-acp",
                displayName: "Legacy Antigravity",
                enabled: true,
                launch: .custom(command: "/usr/local/bin/agy_acp_server", args: [])
            ),
        ]

        let importer = LegacyAgentConfigImporter(store: store, stateFile: stateFile)
        let first = try importer.importLegacyClients(legacySpecs)
        XCTAssertEqual(first.importedCount, 1)
        XCTAssertEqual(first.skippedExistingCount, 1)

        // Repeated run must not duplicate anything.
        let second = try importer.importLegacyClients(legacySpecs)
        XCTAssertEqual(second.importedCount, 0)

        let profiles = try store.load()
        XCTAssertEqual(profiles.count, 2)
        XCTAssertEqual(profiles.first { $0.installation.registryID == "gemini" }?.installation.version, "2.0.0")
        XCTAssertEqual(profiles.first { $0.id == "disabled-custom" }?.enabled, false)
        XCTAssertNil(profiles.first { $0.id == "antigravity-acp" })
    }
}
