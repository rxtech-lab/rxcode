import Foundation
import OSLog
import RxCodeCore
import SwiftUI

/// A draft owns its prepared bytes. Picker URLs disappear with the composer.
nonisolated final class MobileAgentDraftStore: Sendable {
    typealias File = MobileAgentAttachmentDraft.File

    struct Key: Hashable, Sendable {
        fileprivate let value: String
        static func cloud(_ account: String, _ conversation: String) -> Self {
            .init(value: ShareRecipient.key("cloud", account, conversation))
        }
        static func paired(_ account: String, _ peer: String, _ agent: UUID, _ clear: UUID?) -> Self {
            .init(value: ShareRecipient.key("paired", account, peer, agent.uuidString, clear?.uuidString ?? ""))
        }
        static func runtime(_ account: String, _ contact: String, _ conversation: UUID?) -> Self {
            .init(value: ShareRecipient.key("runtime", account, contact, conversation?.uuidString ?? ""))
        }
    }

    struct Draft: Sendable, Equatable {
        var text = ""
        var files: [File] = []
        var projects: [ProjectMentionSelection] = []
        var quote: String?
        var replyID: String?

        var isEmpty: Bool { text.isEmpty && files.isEmpty && quote == nil && replyID == nil }
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.text == rhs.text && lhs.files.map(\.id) == rhs.files.map(\.id)
                && lhs.projects == rhs.projects && lhs.quote == rhs.quote && lhs.replyID == rhs.replyID
        }
    }

    private struct Record: Codable {
        struct Attachment: Codable {
            let id: UUID
            let name: String
            let count: Int
            let image: Bool
        }
        let text: String
        let attachments: [Attachment]
        let projects: [ProjectMentionSelection]
        let quote: String?
        let replyID: String?
        var delivery: UUID?
    }

    // Runtime and paired sends may outlive the SwiftUI screen that submitted them.
    // A replacement screen waits for their result before offering a retry draft.
    @MainActor @Observable final class Flights {
        private var active: [Key: UUID] = [:]
        func begin(_ id: UUID, for key: Key) { active[key] = id }
        func end(_ id: UUID, for key: Key) {
            if active[key] == id { active[key] = nil }
        }
        func delivery(for key: Key) -> UUID? { active[key] }
    }

    @MainActor static let flights = Flights()
    static let shared = MobileAgentDraftStore(
        root: (UITestSupport.cloudCacheDirectory ?? URL.applicationSupportDirectory).appending(path: "AgentDrafts")
    )
    private let root: URL
    private let io = DispatchQueue(label: "app.rxlab.mobile.agent-drafts", qos: .utility)
    private let logger = Logger(subsystem: "app.rxlab.mobile", category: "AgentDrafts")

    init(root: URL) { self.root = root }

    private func read(_ folder: URL) -> Record? {
        guard let data = try? Data(contentsOf: folder.appending(path: "draft.json")) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    private func write(_ record: Record, to folder: URL) throws {
        try JSONEncoder().encode(record).write(to: folder.appending(path: "draft.json"),
                                              options: [.atomic, .completeFileProtection])
    }

    func save(_ draft: Draft, for key: Key, delivery: UUID? = nil) {
        io.async { [self] in
            var folder = root.appending(path: key.value, directoryHint: .isDirectory)
            let manager = FileManager.default
            if draft.isEmpty {
                // The composer also empties when its contents move to a pending bubble.
                if read(folder)?.delivery == nil { try? manager.removeItem(at: folder) }
                return
            }
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                let attachments = try draft.files.map { file in
                    let url = folder.appending(path: file.id.uuidString)
                    if !manager.fileExists(atPath: url.path) {
                        try Data(contentsOf: file.url, options: .mappedIfSafe)
                            .write(to: url, options: [.atomic, .completeFileProtection])
                    }
                    return Record.Attachment(id: file.id, name: file.name, count: file.byteCount, image: file.thumbnail != nil)
                }
                try write(Record(text: draft.text, attachments: attachments, projects: draft.projects,
                                 quote: draft.quote, replyID: draft.replyID, delivery: delivery), to: folder)
                let retained = Set(attachments.map { $0.id.uuidString })
                for name in try manager.contentsOfDirectory(atPath: folder.path)
                    where name != "draft.json" && !retained.contains(name) {
                    try? manager.removeItem(at: folder.appending(path: name))
                }
            } catch {
                logger.error("Could not persist agent draft: \(error.localizedDescription)")
            }
        }
    }

    /// A late acknowledgment or discard must never remove the next message.
    func finish(_ delivery: UUID, for key: Key) {
        io.async { [self] in
            let folder = root.appending(path: key.value)
            if read(folder)?.delivery == delivery { try? FileManager.default.removeItem(at: folder) }
        }
    }

    func load(_ key: Key, pending: UUID? = nil) async -> Draft? {
        await withCheckedContinuation { continuation in
            io.async { [self] in
                let folder = root.appending(path: key.value)
                guard let record = read(folder), pending == nil || record.delivery != pending else {
                    continuation.resume(returning: nil)
                    return
                }
                let files = record.attachments.compactMap { item -> File? in
                    guard let data = try? Data(contentsOf: folder.appending(path: item.id.uuidString)),
                          data.count == item.count else { return nil }
                    return try? File(restoring: item.id, name: item.name, prepared: data, image: item.image)
                }
                continuation.resume(returning: Draft(text: record.text, files: files, projects: record.projects,
                                                     quote: record.quote, replyID: record.replyID))
            }
        }
    }
}

struct MobileAgentDraftPersistence: ViewModifier {
    typealias Store = MobileAgentDraftStore
    let key: Store.Key?
    @Binding var text: String
    let attachments: MobileAgentAttachmentDraft
    @Binding var projects: [ProjectMentionSelection]
    @Binding var quote: String?
    var replyID: Binding<String?> = .constant(nil)
    var pending: UUID?
    var store = Store.shared
    @State private var loaded: Store.Key?

    private var draft: Store.Draft {
        .init(text: text, files: attachments.files, projects: projects, quote: quote, replyID: replyID.wrappedValue)
    }

    private func apply(_ value: Store.Draft) {
        text = value.text
        attachments.files = value.files
        projects = value.projects
        quote = value.quote
        replyID.wrappedValue = value.replyID
    }

    private struct Restore: Equatable {
        let key: Store.Key?
        let flight: UUID?
    }

    func body(content: Content) -> some View {
        let flight = key.flatMap { Store.flights.delivery(for: $0) }
        content
            .task(id: Restore(key: key, flight: flight)) {
                guard loaded != key else { return }
                if loaded != nil { apply(.init()) }
                loaded = nil
                guard let key, flight == nil else { return }
                let saved = await store.load(key, pending: pending)
                guard !Task.isCancelled else { return }
                loaded = key
                if draft.isEmpty, let saved { apply(saved) }
                else if !draft.isEmpty { store.save(draft, for: key) }
            }
            .onChange(of: draft) { _, value in
                guard let key, key == loaded || (flight != nil && !value.isEmpty) else { return }
                store.save(value, for: key)
            }
    }
}
