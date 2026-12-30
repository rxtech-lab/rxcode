import Foundation
import RuntimeProtocol
import Testing
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import RuntimeHost

@Test func runtimeFileShareChecksPermissionsAndPublishesOnlyCompleteBatches() async throws {
    let f = try Fixture(terminalAdapter: """
        #!/bin/sh
        set -eu
        test "$#" -eq 2 && test "$1" = download-attachment || exit 1
        ticket=$(cat)
        case "$ticket" in
            secret-ticket-0) file=photo ;;
            secret-ticket-1|secret-ticket-2) file=text ;;
            *) exit 1 ;;
        esac
        cd "$(dirname "$0")"
        test "$(wc -c < "$file" | tr -d ' ')" = "$2"
        cat "$file"
        """)
    defer { f.cleanup() }
    let phone = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(phone.id, setup: UUID())
    let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .claude, model: nil)
    _ = try f.client("claude", """
        read -r prompt
        printf '%s' "$prompt" > message
        echo '{"type":"system","subtype":"init","session_id":"share-session"}'
        echo '{"type":"result","is_error":false,"session_id":"share-session"}'
        """)
    _ = try await f.runtime.execute(.saveAgent(agent))
    let key = SymmetricKey(size: .bits256)
    let photo = Data([137, 80, 78, 71, 13, 10, 26, 10])
    let text = Data("Test file".utf8)
    let encryptedPhoto = try #require(try AES.GCM.seal(photo, using: key).combined)
    let encryptedText = try #require(try AES.GCM.seal(text, using: key).combined)
    let files = zip(["Image.png", "Test file.md", "Test file.md"], [photo, text, text]).enumerated().map { index, item in
        RuntimeFileShare.File(ticket: "secret-ticket-\(index)", key: key.withUnsafeBytes { Data($0) },
                              filename: item.0, size: item.1.count)
    }
    let batch = RuntimeFileShare(id: UUID(), agent: agent, caption: "", files: files)
    let folder = f.root.appendingPathComponent("agents/\(agent.id)/Shared-\(batch.id)")
    let command = RuntimeCommand.shareAgentFiles(batch)
    _ = try await f.runtime.execute(.grant(phone.id, [.status, .projects, .execute]))
    let limited = try #require(try await f.send(.status, from: phone).status)
    #expect(limited.allows(.conversations) && !limited.allows(.agentSharedFiles))
    #expect(try await f.send(command, from: phone).error == "Device lacks permission")
    _ = try await f.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    #expect(try await f.send(.status, from: phone).status?.allows(.agentSharedFiles) == true)
    await #expect(throws: (any Error).self) {
        _ = try await f.runtime.receiveFiles(batch, device: phone.id) { _ in encryptedPhoto }
    }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    await #expect(throws: RuntimeFailure.self) {
        _ = try await f.runtime.receiveFiles(batch, device: phone.id) { _ in
            _ = try await f.runtime.execute(.grant(phone.id, [.projects, .execute]))
            return encryptedPhoto
        }
    }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    _ = try await f.runtime.execute(.grant(phone.id, RuntimePermission.invited))
    try encryptedPhoto.write(to: f.root.appendingPathComponent("photo"))
    try encryptedText.write(to: f.root.appendingPathComponent("text"))
    let run = try #require(try await f.send(command, from: phone).runs?.first)
    let completed = try await f.wait(run.id, for: .completed)
    let prompt = try String(contentsOf: folder.deletingLastPathComponent().appendingPathComponent("message"), encoding: .utf8)
    #expect(prompt.contains("1-Image.png") && prompt.contains("2-Test_file.md") && prompt.contains("3-Test_file.md"))
    #expect(!String(decoding: try JSONEncoder().encode(completed), as: UTF8.self).contains("secret-ticket"))
    #expect(try Data(contentsOf: folder.appendingPathComponent("1-Image.png")) == photo)
    #expect(try Data(contentsOf: folder.appendingPathComponent("3-Test_file.md")) == text)
    let retry = try await f.send(command, from: phone)
    #expect(retry.runs?.first?.id == run.id)
    #expect(throws: RuntimeFailure.self) {
        _ = try RuntimeFileShare(id: UUID(), agent: agent, caption: "Test", files: Array(repeating: files[0], count: 11)).submission()
    }
}
