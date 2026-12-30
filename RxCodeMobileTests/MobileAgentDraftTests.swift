import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentDraftTests: XCTestCase {
    typealias Store = MobileAgentDraftStore

    func testReopenRestoresPreparedBytesOrderAndReplyWithoutPickerFiles() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = Store.Key.paired("user", "mac", UUID(), nil)
        let store = Store(root: root)
        let photos = try [UIColor.systemGreen, .systemPurple].enumerated().map { index, color in
            let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 60)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 100, height: 60))
            }
            return try Store.File(name: "Photo-\(index).png", data: XCTUnwrap(image.pngData()), requiresImage: true)
        }
        let bytes = try photos.map { try Data(contentsOf: $0.url) }
        let draft = Store.Draft(text: "  Review these\n", files: photos, quote: "Preview", replyID: "reply")
        store.save(draft, for: key)
        _ = await store.load(key)
        for photo in photos { try FileManager.default.removeItem(at: photo.url) }

        let reopened = Store(root: root)
        let saved = await reopened.load(key)
        let restored = try XCTUnwrap(saved)
        XCTAssertEqual(restored, draft)
        XCTAssertEqual(restored.files.map(\.name), photos.map(\.name))
        XCTAssertEqual(restored.files.count, 2)
        for (index, file) in restored.files.enumerated() {
            XCTAssertNotNil(file.thumbnail)
            XCTAssertEqual(try Data(contentsOf: file.url), bytes[index])
            XCTAssertTrue(file.name.hasSuffix(".webp"))
        }
        let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        try FileManager.default.removeItem(at: folder.appending(path: photos[0].id.uuidString))
        let partial = await reopened.load(key)
        XCTAssertEqual(partial?.files.map(\.id), [photos[1].id])
        XCTAssertEqual(partial?.text, draft.text)
        reopened.save(.init(), for: key)
        let empty = await reopened.load(key)
        XCTAssertNil(empty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testDraftIsolationAndDeliveryLifecycle() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root)
        let agent = UUID()
        let keys: [Store.Key] = [
            .paired("a", "mac", agent, nil), .paired("a", "other", agent, nil),
            .paired("a", "mac", agent, UUID()), .paired("a", "mac", UUID(), nil),
            .runtime("a", "linux:agent", nil), .runtime("a", "linux:agent", UUID()),
            .runtime("a", "other:agent", nil), .runtime("b", "linux:agent", nil),
            .cloud("a", "linux:agent"), .cloud("b", "linux:agent"), .cloud("a", "group")
        ]
        for (index, key) in keys.enumerated() { store.save(.init(text: String(index)), for: key) }
        for (index, key) in keys.enumerated() {
            let restored = await store.load(key)
            XCTAssertEqual(restored?.text, String(index))
        }
        let id = UUID()
        store.save(.init(text: "Pending"), for: keys[0], delivery: id)
        store.save(.init(), for: keys[0])
        let hidden = await store.load(keys[0], pending: id)
        XCTAssertNil(hidden)
        let afterRestart = await store.load(keys[0])
        XCTAssertEqual(afterRestart?.text, "Pending")
        store.save(.init(text: "New message"), for: keys[0])
        store.finish(id, for: keys[0])
        let next = await store.load(keys[0])
        XCTAssertEqual(next?.text, "New message")
        store.save(.init(text: "Delivered"), for: keys[0], delivery: id)
        store.finish(id, for: keys[0])
        let delivered = await store.load(keys[0])
        XCTAssertNil(delivered)
    }
}

extension MobileAgentDraftTests {
    @MainActor @Observable final class Fields {
        var text = ""
        var files = MobileAgentAttachmentDraft()
        var projects: [ProjectMentionSelection] = []
        var quote: String?
        var key = Store.Key.runtime("user", UUID().uuidString, UUID())
    }

    private struct Editor: View {
        @Bindable var fields: Fields
        let store: Store
        var body: some View {
            TextField("Message", text: $fields.text)
                .modifier(MobileAgentDraftPersistence(key: fields.key, text: $fields.text,
                    attachments: fields.files, projects: $fields.projects, quote: $fields.quote, store: store))
        }
    }

    func testComposerReopenDuringDeliveryAndAccountSwitch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let fields = Fields()
        let key = fields.key
        let other = Store.Key.runtime("other", "host:agent", UUID())
        let delivery = UUID()
        store.save(.init(text: "Still sending"), for: key, delivery: delivery)
        Store.flights.begin(delivery, for: key)
        window.rootViewController = UIHostingController(rootView: Editor(fields: fields, store: store))
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(fields.text.isEmpty)
        Store.flights.end(delivery, for: key)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(fields.text, "Still sending")
        fields.text = "My edit"
        fields.quote = "Previous question"
        try await Task.sleep(for: .milliseconds(250))
        fields.key = other
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(fields.text, "")
        XCTAssertNil(fields.quote)
        let reopened = Fields()
        reopened.key = key
        window.rootViewController = UIHostingController(rootView: Editor(fields: reopened, store: store))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(reopened.text, "My edit")
        XCTAssertEqual(reopened.quote, "Previous question")
        reopened.text = ""
        reopened.quote = nil
        try await Task.sleep(for: .milliseconds(250))
        let cleared = await store.load(key)
        XCTAssertNil(cleared)
    }
}
