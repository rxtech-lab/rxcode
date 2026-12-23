import AppKit
import AVFoundation
import RxAgentCore
import RxAgentVoice
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCode

extension DesktopThreadCallTests {
    func testWebRTCAudioRoundTripResamplesWithoutStartingMacHardware() async throws {
        let baseline = LocalCallAudioMetrics.snapshot
        let mac = PairedVoiceAudioDriver(), phone = PairedVoiceAudioDriver()
        let macFormat = VoicePCMFormat(sampleRate: 16_000, channels: 1)
        let phoneFormat = VoicePCMFormat(sampleRate: 24_000, channels: 1)
        let macFrames = try await mac.start(format: macFormat)
        let phoneFrames = try await phone.start(format: phoneFormat)
        var relay: VoiceCallMedia.Relay?
        let env = ProcessInfo.processInfo.environment
        if env["RXCODE_TEST_VOICE_RELAY_ONLY"] == "1" {
            relay = try .init(urls: [XCTUnwrap(env["RXCODE_TEST_VOICE_TURN_URL"])],
                              username: XCTUnwrap(env["RXCODE_TEST_VOICE_TURN_USER"]),
                              credential: XCTUnwrap(env["RXCODE_TEST_VOICE_TURN_PASSWORD"]),
                              expiresAt: .now.addingTimeInterval(60))
        }
        var macPeer: PairedVoicePeer?, phonePeer: PairedVoicePeer?
        let ready = expectation(description: "Both audio-only peers connected")
        ready.expectedFulfillmentCount = 2
        macPeer = try PairedVoicePeer(factory: mac.device.makeFactory, relay: relay, signal: { signal in
            Task { do { try await phonePeer?.apply(signal) } catch { XCTFail(error.localizedDescription) } }
        }, changed: { state in if state == .connected { ready.fulfill() } })
        phonePeer = try PairedVoicePeer(factory: phone.device.makeFactory, relay: relay, signal: { signal in
            Task { do { try await macPeer?.apply(signal) } catch { XCTFail(error.localizedDescription) } }
        }, changed: { state in if state == .connected { ready.fulfill() } })
        defer {
            mac.stop(); phone.stop()
            macPeer?.close(); phonePeer?.close()
            macPeer = nil; phonePeer = nil
            mac.device.shutdown(); phone.device.shutdown()
        }
        try await macPeer?.offer(relay: relay)
        await fulfillment(of: [ready], timeout: 15)
        macPeer?.setSending(true)
        phonePeer?.setSending(true)
        mac.setCaptureEnabled(true)
        phone.setCaptureEnabled(true)
        let macHeard = expectation(description: "Decoded phone PCM reached the engine at 16 kHz")
        let phoneHeard = expectation(description: "Resampled assistant PCM reached the phone")
        func listen(_ stream: AsyncStream<VoiceAudioFrame>, _ format: VoicePCMFormat, _ done: XCTestExpectation) -> Task<Void, Never> {
            Task {
                for await frame in stream {
                    guard frame.format == format else { XCTFail("Incorrect PCM format"); return }
                    if frame.data.withUnsafeBytes({ $0.bindMemory(to: Int16.self).contains { abs(Int($0)) > 200 } }) {
                        done.fulfill()
                        return
                    }
                }
            }
        }
        let first = listen(macFrames, macFormat, macHeard), second = listen(phoneFrames, phoneFormat, phoneHeard)
        defer { first.cancel(); second.cancel() }
        let wave = (0..<16_000).map { Int16(10_000 * sin(2 * .pi * 440 * Double($0) / 16_000)) }
        let frame = try VoiceAudioFrame(data: wave.withUnsafeBytes { Data($0) }, format: macFormat)
        try mac.play(frame)
        try phone.play(frame)
        await fulfillment(of: [macHeard, phoneHeard], timeout: 8)
        if relay != nil {
            for peer in [macPeer, phonePeer] {
                let types = await peer?.selectedCandidateTypes()
                XCTAssertEqual(types?.local, "relay")
                XCTAssertEqual(types?.remote, "relay")
            }
        }
        mac.setCaptureEnabled(false)
        XCTAssertNil(mac.device.receivePCM)
        mac.flush()
        XCTAssertGreaterThan(mac.transmittedDuration, .zero)
        XCTAssertEqual(mac.heardDuration, .zero)
        XCTAssertEqual(LocalCallAudioMetrics.snapshot, baseline)
    }
}
