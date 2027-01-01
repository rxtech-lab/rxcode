import Foundation
import RxCodeExtensionSDK
import Testing
@testable import RxCodeCore

@Suite struct PlanVideoTests {
    let sample = #"{"scenes":[{"kind":"architecture","title":"Ready","labels":["A","B"],"narration":"From A to B.","motion":"flow"}]}"#
    @Test func pastedCredentials() throws {
        try PlanVideoLedger.checkSource("Store the API key in Keychain. Pass Bearer <token>.")
        for value in ["Bearer " + String(repeating: "z", count: 40), "-----BEGIN PRIVATE KEY-----",
                      "api_key=" + String(repeating: "x", count: 30)] {
            #expect(throws: PlanVideoFailure.self) { try PlanVideoLedger.checkSource(value) }
        }
    }

    @Test func speechResponse() throws {
        let data = Data(#"{"audio_base64":"AQID","mime_type":"audio/mpeg","duration_seconds":1}"#.utf8)
        #expect(try PlanSpeechResponse.audio(data) == Data([1,2,3]))
        let missing = Data(#"{"audio_base64":"","mime_type":"audio/mpeg"}"#.utf8)
        #expect(throws: PlanVideoFailure.self) { try PlanSpeechResponse.audio(missing) }
        let prices = Data(#"{"models":[{"id":"azure-neural-tts","mediaPrice":{"unit":"characters","usd":0.00008}}]}"#.utf8)
        #expect(try PlanSpeechResponse.model(prices, voice: "en-US-JennyNeural").perThousand == 0.08)
        #expect(throws: PlanVideoFailure.self) { try PlanSpeechResponse.model(prices, voice: "DragonHD") }
    }

    @Test func sceneChecks() throws {
        let doc = try PlanVideoDocument.checked(Data(sample.utf8))
        #expect(doc.scenes.count == 1)
        for bad in [sample.replacingOccurrences(of: "flow", with: "javascript"),
                    sample.replacingOccurrences(of: "Ready", with: String(repeating: "界", count: 31)),
                    sample.replacingOccurrences(of: #""labels""#, with: #""file":"/etc/passwd","labels""#),
                    #"{"scenes":[]}"#] {
            #expect(throws: PlanVideoFailure.self) { try PlanVideoDocument.checked(Data(bad.utf8)) }
        }
        #expect(throws: PlanVideoFailure.self) { try doc.composition(template: "/*PLAN_DATA*/", frames: [-1], style: .technical) }
        #expect(Set(PlanVideoSettings.Length.allCases.map(\.guidance)).count == 3)
    }
    @Test func oneSceneEdit() throws {
        let scene = try PlanVideoDocument.checked(Data(sample.utf8)).scenes[0]
        let replacement = try PlanVideoDocument.checked(Data(sample.replacingOccurrences(of: "Ready", with: "Done").utf8)).scenes[0]
        let original = PlanVideoDocument(scenes: [scene, scene])
        let edited = PlanVideoDocument(scenes: [replacement, scene])
        try edited.checkEdit(of: original, scene: 0)
        #expect(throws: PlanVideoFailure.self) { try edited.checkEdit(of: original, scene: 1) }
        #expect(throws: PlanVideoFailure.self) { try edited.checkEdit(of: original, scene: 2) }
    }

    @Test func duplicateBriefRetainsMarkdown() throws {
        let source = "A\n~~~plan-video\none\n~~~\nB\n~~~plan-video\ntwo\n~~~"
        #expect(PlanVisualBlock.find(in: source).map(\.content) == ["one"])
        #expect(PlanVisualBlock.find(in: source, includeDuplicates: true).map(\.content) == ["one", "two"])
        #expect(PlanVisualBlock.replacing(in: source) { _ in "" }.contains("two"))
    }

    @Test func planProfile() throws {
        func manifest(_ name: String = "plan-video", extras: [String] = []) throws -> ExtensionManifest {
            let permissions = ExtensionPermission.ID.planPermissions.map(\.rawValue) + extras
            let values: [String: Any] = [
                "id": ExtensionManifest.flowcyCutID, "version": "1.0", "name": "FlowcyCut",
                "readme": "README.md", "pluginAPI": "2.1", "minimumMacOSVersion": "26.2", "architectures": ["arm64"],
                "permissions": permissions.map { ["id": $0] },
                "contributes": ["planSections": [["id": name, "title": "Plan Video", "icon": "film",
                    "handler": "planVideo", "requiredPermissions": permissions] as [String: Any]]]
            ]
            return try JSONDecoder().decode(ExtensionManifest.self, from: JSONSerialization.data(withJSONObject: values))
        }
        let valid = try manifest()
        try valid.validate()
        #expect(valid.permissions == valid.effectivePermissions)
        #expect(throws: ExtensionManifest.ValidationError.self) { try valid.validate(supportedAPI: "2.0") }
        #expect(throws: ExtensionManifest.ValidationError.self) { try manifest("storyboard").validate() }
        #expect(throws: ExtensionManifest.ValidationError.self) { try manifest(extras: ["project.read"]).validate() }
        #expect(throws: ExtensionManifest.ValidationError.self) { try valid.validate(providerOwners: ["plan:plan-video":"org.other"]) }
    }

    func approval() -> PlanVideoLedger.Approval {
        var settings = PlanVideoSettings()
        settings.selection = .init(agentID: "agent", providerID: "fixture", modelID: "test", runtimeID: "local")
        return .init(plan: UUID(), revision: UUID(), settings: settings, account: "one", session: UUID(),
                     source: "Plan", instructions: "Explain")
    }

    @Test func interruptionAndDuplicateProtection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let job = try PlanVideoLedger(root: root, approval: approval())
        let bytes = Data(sample.utf8)
        let first = Task {
            try await job.perform(index: 0, speech: false, input: bytes, authorize: {}) { _ in
                try await Task.sleep(for: .seconds(13))
                return bytes
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        let restored = try PlanVideoLedger(root: root, approval: job.approval)
        await #expect(throws: PlanVideoFailure.self) {
            try await restored.perform(index: 0, speech: false, input: bytes, authorize: {}) { _ in
                Issue.record("repeated a pending request")
                return Data()
            }
        }
        #expect(try await first.value == bytes)
        let result = try await restored.perform(index: 0, speech: false, input: bytes, authorize: {}) { _ in
            Issue.record("repeated completed direction")
            return Data()
        }
        #expect(try PlanVideoDocument.checked(result).scenes.count == 1)
        let audio = try await restored.perform(index: 0, speech: true, input: bytes, authorize: {}) { _ in
            try await Task.sleep(for: .seconds(13))
            return Data("speech".utf8)
        }
        #expect(audio == Data("speech".utf8))
        let owner = restored.approval.account
        #expect(try PlanVideoLedger.savedSpeech(in: restored.folder, account: owner, index: 0, input: bytes) == audio)
        #expect(try PlanVideoLedger.savedSpeech(in: restored.folder, account: "other", index: 0, input: bytes) == nil)
        #expect(try PlanVideoLedger.savedSpeech(in: restored.folder, account: owner, index: 0, input: Data()) == nil)
        await #expect(throws: PlanVideoFailure.self) {
            try await restored.perform(index: 3, speech: false, input: bytes, authorize: {}) { _ in Data() }
        }
    }

    actor Authorization {
        var active = true
        func revoke() { active = false }
        func check() throws { if !active { throw CancellationError() } }
    }

    @Test(arguments: ["disconnect", "account", "cancel"]) func interrupted(_ reason: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = Authorization()
        let job = try PlanVideoLedger(root: root, approval: approval())
        let operation = Task {
            try await job.perform(index: 0, speech: true, input: Data(), authorize: { try await auth.check() }) { _ in
                if reason == "disconnect" { throw URLError(.networkConnectionLost) }
                if reason == "account" { await auth.revoke() }
                if reason == "cancel" { try await Task.sleep(for: .seconds(30)) }
                return Data([1])
            }
        }
        if reason == "cancel" {
            try await Task.sleep(for: .milliseconds(200))
            operation.cancel()
        }
        await #expect(throws: PlanVideoFailure.self) { try await operation.value }
        let restored = try PlanVideoLedger(root: root, approval: job.approval)
        await #expect(throws: PlanVideoFailure.self) {
            try await restored.perform(index: 0, speech: true, input: Data(), authorize: {}) { _ in
                Issue.record("repeated an ambiguous request")
                return Data()
            }
        }
        #expect(!FileManager.default.fileExists(atPath: job.folder.appending(path: "speech-0.data").path))
    }
}
