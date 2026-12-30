import AgentManagementUI
import Intents
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

enum ShareDestination {
    case cloud(CloudAgentContact)
    case paired(AgentHubAgent, String)
    case runtime(RemoteAgentContact)

    static func visible(state: MobileAppState, cloud: FlowcyAgentState) -> [Self] {
        var people = cloud.cloudContacts.filter { $0.allows(.chat) && $0.status != "archived" }.map(Self.cloud)
        if state.isPaired && !state.pairedDesktopPubkey.isEmpty {
            people += state.agentHub.agents.filter { $0.capacities?.contains("chat") != false }
                .map { .paired($0, state.pairedDesktopPubkey) }
        }
        people += RemoteAgents.contacts.filter(\.canChat).map(Self.runtime)
        return people
    }

    func id(account: String) -> String {
        switch self {
        case .cloud(let agent): ShareRecipient.key(account, "cloud", agent.id)
        case .paired(let agent, let peer): ShareRecipient.key(account, "mac", peer, agent.id.uuidString)
        case .runtime(let agent): ShareRecipient.key(account, "runtime", agent.id)
        }
    }

    func entry(account: String, state: MobileAppState, cloud: FlowcyAgentState) -> ShareEntry {
        let name: String
        let source: String
        let avatar: any AgentAvatar
        let kind: ShareRecipient.Kind
        var runtimeFiles: Bool?
        switch self {
        case .cloud(let agent):
            kind = .cloud
            name = agent.name
            source = "Cloud · @" + agent.slug
            avatar = agent.avatarSource(api: cloud.cloudTransport as? CloudAgentClient)
        case .paired(let agent, _):
            kind = .paired
            name = agent.profile.displayName
            source = state.pairedDesktopName.isEmpty ? "Paired Mac" : state.pairedDesktopName
            avatar = MobileAgentIdentity(agent: agent, state: state).avatar.source
        case .runtime(let contact):
            name = contact.name
            runtimeFiles = contact.acceptsSharedFiles
            source = contact.machineName + (contact.acceptsSharedFiles ? " · New chat" : " · Text and links only")
            kind = .runtime
            avatar = contact.mobileAvatar
        }
        let person = ShareRecipient(id: id(account: account), account: ShareRecipient.key(account),
                                    name: name, source: source, kind: kind, runtimeFiles: runtimeFiles)
        return ShareEntry(person: person, avatar: avatar)
    }

    static func donate(_ id: String) {
        Task {
            let recipient = await Task.detached {
                try? AgentShareStore.shared().recipients().first { $0.id == id }
            }.value
            await recipient?.donate()
        }
    }
}

struct ShareEntry {
    var person: ShareRecipient
    let avatar: any AgentAvatar

    func thumbnail() async -> Data? {
        let asset = try? await avatar.asset(for: .idle)
        guard !Task.isCancelled else { return nil }
        let renderer = ImageRenderer(content: artwork(asset)
            .frame(width: 96, height: 96)
            .background(Color(red: 0.88, green: 0.91, blue: 0.99)))
        return renderer.uiImage?.pngData()
    }

    @ViewBuilder private func artwork(_ asset: AvatarAsset?) -> some View {
        switch asset {
        case .live2D(let rig): Live2DPreviewView(rig: rig, playing: false)
        case .portrait(let image): portrait(image)
        case .frames(let images, _):
            if let first = images.first { portrait(first) }
        case .atlas(let image, let columns, let rows, let row, _, _):
            if columns > 0, rows > 0,
               let frame = image.cropping(to: CGRect(x: 0, y: (row ?? 0) * image.height / rows,
                   width: image.width / columns, height: image.height / rows)) { portrait(frame) }
        case nil:
            Group {
                switch avatar.fallback {
                case .symbol(let symbol): Image(systemName: symbol)
                case .initials(let text): Text(text)
                }
            }
            .font(.system(size: 40, weight: .semibold))
            .foregroundStyle(Color.indigo)
        }
    }

    private func portrait(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1).resizable().scaledToFill()
    }
}

/// Serialize publication across scenes and remove suggestions when a contact disappears.
actor AgentShareDirectory {
    static let shared = AgentShareDirectory()
    private var revision = UUID()
    private var portraitRevisions: [String: String] = [:]

    private var known: [String: ShareRecipient] = [:]

    func publish(_ entries: [ShareEntry], account: String?, cloudReady: Bool, macReady: Bool) async throws {
        try Task.checkCancellation()
        let token = UUID()
        revision = token
        let store = try AgentShareStore.shared()
        let previous = (try? store.recipients()) ?? []
        var recipients = entries.map(\.person)
        let currentIDs = Set(recipients.map(\.id))
        let portraits = Dictionary(previous.map { ($0.id, $0.portrait) }, uniquingKeysWith: { _, last in last })
        for index in recipients.indices { recipients[index].portrait = portraits[recipients[index].id] ?? nil }
        try store.publish(recipients)
        // Starting with an empty in-memory directory must not erase the
        // system's interaction history before a live snapshot arrives.
        for old in previous { known[old.id] = old }
        let owner = account.map { ShareRecipient.key($0) }
        let removed = known.values.filter { old in
            guard !currentIDs.contains(old.id) else { return false }
            if old.account != owner { return true }
            switch old.kind {
            case .cloud: return cloudReady
            case .paired: return macReady
            case .runtime: return true
            }
        }
        for old in removed {
            guard revision == token else { return }
            known[old.id] = nil
            try? await INInteraction.delete(with: old.id)
        }
        var revisions: [String: String] = [:]
        for (index, entry) in entries.enumerated() {
            try Task.checkCancellation()
            guard revision == token else { return }
            let id = entry.person.id
            let key = await entry.avatar.revision
            revisions[id] = key
            if portraitRevisions[id] != key || recipients[index].portrait == nil {
                if let data = await entry.thumbnail() { recipients[index].portrait = data }
            }
        }
        try Task.checkCancellation()
        if revision == token {
            try store.publish(recipients)
            portraitRevisions = revisions
        }
    }
}
