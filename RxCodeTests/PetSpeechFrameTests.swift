import AppKit
import AVFoundation
import Foundation
import RxAgentVoice
import RxAgentCore
import RxAgentManagement
import Testing
@testable import RxCode
import RxCodeCore

struct PetSpeechFrameTests {
    @Test("Every pet pose has aligned transparent open and closed artwork")
    @MainActor
    func everyPetSpeechPairs() throws {
        let folder = componentTestRoot.appending(path: "RxCode/Resources/Pet")
        for look in PetLook.builtins {
            let kind = try #require(look.preset)
            let character = PetCharacter.preset(kind, folder: folder)
            #expect(character.closedMouthSheetURLs.count == 4)
            #expect(character.openMouthSheetURLs.count == 4)
            let atlas = try #require(PetSpriteCache.shared.atlas(for: character))
            for row in 0..<8 {
                try #require(atlas.closedFrames[row].count == 24)
                try #require(atlas.openFrames[row].count == 24)
                for col in 0..<24 {
                    let closed = try pixels(atlas.closedFrames[row][col])
                    let open = try pixels(atlas.openFrames[row][col])
                    #expect(closed != open)
                    #expect(closed[3] == 0 && open[3] == 0)
                    let spec = atlas.manifest.frames[row * 24 + col]
                    let mouth = try #require(spec.mouth)
                    let changedRegion = CGRect(x: mouth.x - 3, y: mouth.y - 6,
                        width: mouth.width + 6, height: max(17, mouth.height + 12))
                    let frameWidth = atlas.closedFrames[row][col].width
                    for offset in stride(from: 0, to: closed.count, by: 4) where closed[offset..<(offset + 4)] != open[offset..<(offset + 4)] {
                        let pixel = offset / 4
                        #expect(changedRegion.contains(CGPoint(x: pixel % frameWidth, y: pixel / frameWidth)))
                    }
                }
            }
        }
    }

    @Test("Speech pairs survive pack export, import and missing-pair rejection")
    @MainActor
    func speechPackRoundTrip() async throws {
        let suite = "SpeechPairs-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = PetLookStore(defaults: defaults, storageDirectory: root.appendingPathComponent("installed"))
        let preset = try stagePetPreset(.robot)
        defer { try? FileManager.default.removeItem(at: preset) }
        let exported = try await store.exportPack(id: "rxcode-buddy", to: root)
        let draft = try await store.preparePack(at: exported)
        #expect(draft.hasSpeechFrames == true)
        #expect(draft.character.closedMouthSheetURLs.count == 4)
        #expect(draft.character.openMouthSheetURLs.count == 4)
        let source = try #require(PetSpriteCache.shared.atlas(for: .rxcodeBuddy))
        let imported = try #require(PetSpriteCache.shared.atlas(for: draft.character))
        for row in 0..<8 {
            for col in 0..<24 {
                #expect(try pixels(source.closedFrames[row][col]) == pixels(imported.closedFrames[row][col]))
                #expect(try pixels(source.openFrames[row][col]) == pixels(imported.openFrames[row][col]))
            }
        }
        try FileManager.default.removeItem(at: exported.appendingPathComponent("atlas-3-open.png"))
        do { _ = try await store.preparePack(at: exported); Issue.record("A missing speech sheet was accepted") } catch { }
        #expect(store.selectedID == "rxcode-buddy")
    }

    @Test("Quiet gaps, future audio and muted speech select the closed frame")
    func mouthFollowsPlayback() {
        let envelope = PetSpeechEnvelope()
        envelope.setEnabled(true)
        envelope.append([.init(time: 10, level: 0.8), .init(time: 10.02, level: 0)])
        #expect(!envelope.isMouthOpen(at: 9.99))
        #expect(envelope.isMouthOpen(at: 10.01))
        #expect(envelope.isMouthOpen(at: 10.04))
        #expect(envelope.isMouthOpen(at: 10.07))
        #expect(!envelope.isMouthOpen(at: 10.20))
        envelope.setEnabled(false)
        #expect(!envelope.isMouthOpen(at: 10.01))
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data)
        return Data(bytes: bytes, count: context.bytesPerRow * image.height)
    }
}
