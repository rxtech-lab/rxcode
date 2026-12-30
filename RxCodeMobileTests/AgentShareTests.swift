import Foundation
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import XCTest
@testable import RxCodeMobile

@MainActor
final class AgentShareTests: XCTestCase {
    private let owner = ShareRecipient.key("one")
    private let recipient = ShareRecipient(id: "agent", account: ShareRecipient.key("one"), name: "Nova",
                                           source: "Cloud", kind: .cloud)

    private func store() throws -> AgentShareStore {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = try AgentShareStore(root: root)
        try store.publish([recipient])
        return store
    }

    func testMixedShareSurvivesRestartAndPreservesDuplicatesAndOrder() throws {
        let store = try store()
        let id = UUID()
        let first = UUID()
        let last = UUID()
        let stage = store.staging(id)
        try AgentShareStore.makeFolder(stage)
        let link = try XCTUnwrap(URL(string: "https://example.org/a?q=1"))
        let share = AgentShare(id: id, created: .now, recipient: recipient,
            items: [.file(id: first, name: "test.md"), .link(link), .text("Review"),
                    .link(link), .file(id: last, name: "test.md")], note: "Two versions")
        try Data([1]).write(to: stage.appending(path: first.uuidString))
        XCTAssertThrowsError(try store.commit(share))
        XCTAssertTrue(try store.pending(account: owner).isEmpty)
        try Data([2]).write(to: stage.appending(path: last.uuidString))
        try store.commit(share)
        let reopened = try AgentShareStore(root: store.root)
        XCTAssertTrue(try reopened.pending(account: ShareRecipient.key("two")).isEmpty)
        let saved = try XCTUnwrap(reopened.pending(account: owner).first)
        XCTAssertEqual(saved.items, share.items)
        XCTAssertEqual(saved.id, id)
        XCTAssertEqual(saved.text, "Two versions\n\nhttps://example.org/a?q=1\n\nReview\n\nhttps://example.org/a?q=1")
        XCTAssertEqual(try saved.files.map { try Data(contentsOf: reopened.folder(id).appending(path: $0.id.uuidString)) },
                       [Data([1]), Data([2])])
    }

    func testRemovedRecipientAndWrongAccountCannotCommit() throws {
        let store = try store()
        let share = AgentShare(id: UUID(), created: .now, recipient: recipient, items: [.text("Private")], note: "")
        try AgentShareStore.makeFolder(store.staging(share.id))
        try store.publish([])
        XCTAssertThrowsError(try store.commit(share))
        try store.publish([.init(id: recipient.id, account: ShareRecipient.key("other"), name: "Nova",
                                 source: "Cloud", kind: .cloud)])
        XCTAssertThrowsError(try store.commit(share))
        XCTAssertTrue(try store.pending(account: owner).isEmpty)
    }

    func testRecipientIdentityIncludesAccountAndHost() {
        let profile = AgentHubAgent(profile: AgentProfile(name: "Harper"), modelLabel: "Codex")
        let first = ShareDestination.paired(profile, "first")
        let second = ShareDestination.paired(profile, "second")
        XCTAssertNotEqual(first.id(account: "a"), second.id(account: "a"))
        XCTAssertNotEqual(first.id(account: "a"), first.id(account: "b"))
    }

    func testRuntimeAcceptsImagesAndDocumentsOnlyWithCurrentFileAccess() throws {
        let store = try store()
        var runtime = ShareRecipient(id: "r", account: owner, name: "Scout", source: "Runtime", kind: .runtime)
        let original = runtime
        runtime.runtimeFiles = true
        let files = ["Photo.heic", "notes.txt", "notes.txt"].map { AgentShare.Item.file(id: UUID(), name: $0) }
        let share = AgentShare(id: UUID(), created: .now, recipient: runtime, items: files, note: "")
        let folder = store.staging(share.id)
        try AgentShareStore.makeFolder(folder)
        for file in share.files { try Data([1]).write(to: folder.appending(path: file.id.uuidString)) }
        try store.publish([original])
        XCTAssertThrowsError(try store.commit(share))
        try store.publish([runtime])
        try store.commit(share)
        let saved = try XCTUnwrap(store.pending(account: owner).first)
        XCTAssertTrue(saved.recipient.acceptsFiles)
        XCTAssertEqual(saved.items, files)
    }

    func testRejectsPartialAndOversizedMessages() throws {
        let file = AgentShare.Item.file(id: UUID(), name: "notes.md")
        let runtime = ShareRecipient(id: "r", account: owner, name: "Harper", source: "Runtime", kind: .runtime)
        func validate(_ items: [AgentShare.Item], to person: ShareRecipient) throws {
            try AgentShare(id: UUID(), created: .now, recipient: person, items: items, note: "").validate()
        }
        XCTAssertThrowsError(try validate([.text("Review"), file], to: runtime))
        XCTAssertThrowsError(try validate([.text("  ")], to: recipient))
        XCTAssertThrowsError(try validate(Array(repeating: file, count: 11), to: recipient))
        XCTAssertThrowsError(try validate([.text(String(repeating: "a", count: 32_001))], to: recipient))
        XCTAssertNoThrow(try validate([file], to: recipient))
    }
}
