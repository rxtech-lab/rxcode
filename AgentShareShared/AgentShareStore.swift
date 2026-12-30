import CryptoKit
import Foundation
import Intents

nonisolated struct ShareRecipient: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let account: String
    let name: String
    let source: String
    enum Kind: String, Codable, Sendable { case cloud, paired, runtime }
    let kind: Kind
    var runtimeFiles: Bool?
    var acceptsFiles: Bool { kind != .runtime || runtimeFiles == true }
    var portrait: Data?

    static func key(_ parts: String...) -> String {
        SHA256.hash(data: Data(parts.map { "\($0.utf8.count):\($0)" }.joined().utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    @MainActor func donate() async {
        let person = INPerson(personHandle: .init(value: id, type: .unknown), nameComponents: nil,
                              displayName: name, image: portrait.map { INImage(imageData: $0) },
                              contactIdentifier: nil, customIdentifier: id)
        // No message body, attachment URLs, account keys or host credentials go to Siri.
        let intent = INSendMessageIntent(recipients: [person], outgoingMessageType: .outgoingMessageText,
            content: nil, speakableGroupName: nil, conversationIdentifier: id, serviceName: nil,
            sender: nil, attachments: nil)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .outgoing
        interaction.groupIdentifier = id
        try? await interaction.donate()
    }
}

nonisolated struct AgentShare: Codable, Identifiable, Sendable {
    enum Item: Codable, Equatable, Sendable {
        case text(String)
        case link(URL)
        case file(id: UUID, name: String)

        var label: String {
            switch self {
            case .text(let text): text
            case .link(let url): url.absoluteString
            case .file(_, let name): name
            }
        }
    }
    let id: UUID
    let created: Date
    let recipient: ShareRecipient
    let items: [Item]
    let note: String

    var files: [(id: UUID, name: String)] {
        items.compactMap {
            if case .file(let id, let name) = $0 { return (id, name) }
            return nil
        }
    }

    var text: String {
        ([note] + items.compactMap {
            if case .file = $0 { return nil }
            return $0.label
        }).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func validate() throws {
        guard !items.isEmpty, files.count <= 10, text.utf16.count <= 32_000,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty
        else { throw ShareFailure.invalidSize }
        guard recipient.acceptsFiles || files.isEmpty else { throw ShareFailure.textOnly }
    }
}

nonisolated enum ShareFailure: LocalizedError {
    case unavailable, invalidSize, unsupported, textOnly, access
    var errorDescription: String? {
        switch self {
        case .unavailable: "Shared storage is unavailable. Open RxCode and try again."
        case .invalidSize: "Share up to 10 files of 25 MB each and 32,000 characters per message."
        case .unsupported: "An item could not be read. Share text, web links or regular files."
        case .textOnly: "Update the runtime and allow chat and file changes to share attachments."
        case .access: "The selected agent is unavailable. Check the account, connection and chat access in RxCode."
        }
    }
}

/// Directory snapshots only help choose a destination. The app resolves and
/// authorizes each opaque recipient ID again before uploading any bytes.
nonisolated struct AgentShareStore: Sendable {
    let root: URL
    static let maxBytes = 25 * 1024 * 1024
    static func shared() throws -> Self {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.rxlab.rxcodemobile")
        else { throw ShareFailure.unavailable }
        return try Self(root: group.appending(path: "AgentShares", directoryHint: .isDirectory))
    }

    init(root: URL) throws {
        self.root = root
        try Self.makeFolder(root)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = root
        try url.setResourceValues(values)
    }

    static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
    }

    private var index: URL { root.appending(path: "recipients.json") }
    func recipients() throws -> [ShareRecipient] {
        guard FileManager.default.fileExists(atPath: index.path) else { return [] }
        return try JSONDecoder().decode([ShareRecipient].self, from: Data(contentsOf: index))
    }

    func publish(_ people: [ShareRecipient]) throws {
        try JSONEncoder().encode(people).write(to: index, options: [.atomic, .completeFileProtection])
    }

    func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }
    func staging(_ id: UUID) -> URL { root.appending(path: ".stage-" + id.uuidString, directoryHint: .isDirectory) }

    func commit(_ share: AgentShare) throws {
        try share.validate()
        guard try recipients().contains(where: {
            $0.id == share.recipient.id && $0.account == share.recipient.account && (share.files.isEmpty || $0.acceptsFiles)
        })
        else { throw ShareFailure.access }
        let stage = staging(share.id)
        for file in share.files {
            let url = stage.appending(path: file.id.uuidString)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                  size > 0, size <= Self.maxBytes else { throw ShareFailure.invalidSize }
        }
        try JSONEncoder().encode(share).write(to: stage.appending(path: "manifest.json"), options: [.atomic, .completeFileProtection])
        // A single same-volume rename makes the entire batch visible.
        try FileManager.default.moveItem(at: stage, to: folder(share.id))
    }

    func pending(account: String) throws -> [AgentShare] {
        let fm = FileManager.default
        let urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
        var queue: [AgentShare] = []
        for url in urls {
            if url.lastPathComponent.hasPrefix(".stage-") {
                if let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate,
                   date.timeIntervalSinceNow < -86400 { try? fm.removeItem(at: url) }
                continue
            }
            guard let id = UUID(uuidString: url.lastPathComponent) else { continue }
            let share = try JSONDecoder().decode(AgentShare.self, from: Data(contentsOf: url.appending(path: "manifest.json")))
            if id == share.id, share.recipient.account == account { queue.append(share) }
        }
        return queue.sorted { $0.created < $1.created }
    }
}
