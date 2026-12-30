import RuntimeProtocol
import RxAgentManagement
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

/// Only the foreground app owns authentication and the encrypted transports.
struct AgentShareDelivery: ViewModifier {
    let agent: FlowcyAgentState
    @Environment(MobileCloudState.self) private var cloud
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.scenePhase) private var phase
    @State private var status: String?
    @State private var failure: String?
    @State private var failedShare: AgentShare?
    @State private var attempt = 0
    @State private var loadedAccount: String?
    @State private var waitingForMac = false
    // Multiple scenes can become active together. Only one may drain the App Group.
    private static var drainingAccounts = Set<String>()

    private struct Snapshot: Equatable {
        let loadedAccount: String?
        let signedIn: Bool
        let restoring: Bool
        let account: String?
        let peer: String
        let host: String
        let local: [MacEntry]
        let liveHub: Bool
        let contacts: [CloudAgentContact]
        let runtime: [String]
    }

    // Frequent typing, read receipts and progress changes do not change the picker.
    private struct MacEntry: Equatable {
        let id: UUID
        let name: String
        let symbol: String
        let look: String?
        let portrait: Data?
        let sprite: Data?
        let canChat: Bool

        init(_ agent: AgentHubAgent) {
            id = agent.id
            name = agent.profile.displayName
            symbol = agent.profile.symbol
            look = agent.profile.petLookId
            portrait = agent.avatarPNG
            sprite = agent.petSpritePNG
            canChat = agent.capacities?.contains("chat") != false
        }
    }

    private var account: String? {
        guard !cloud.isRestoring, let account = cloud.projectSearchAccountID, agent.activeAccountID == account else { return nil }
        return account
    }

    func body(content: Content) -> some View {
        let snapshot = Snapshot(loadedAccount: loadedAccount, signedIn: cloud.isSignedIn,
            restoring: cloud.isRestoring, account: account,
            peer: state.pairedDesktopPubkey, host: state.pairedDesktopName,
            local: state.isPaired ? state.agentHub.agents.map { MacEntry($0) } : [],
            liveHub: state.receivedLiveAgentHub, contacts: agent.cloudContacts,
            runtime: RemoteAgents.contacts.filter(\.canChat).map { $0.id + $0.name + $0.machineName + $0.avatar.revision + String($0.acceptsSharedFiles) })
        content
            .task(id: snapshot) {
                guard !cloud.isRestoring, !cloud.isSignedIn || account != nil else { return }
                let entries = account.map { account in
                    ShareDestination.visible(state: state, cloud: agent).map {
                        $0.entry(account: account, state: state, cloud: agent)
                    }
                } ?? []
                try? await AgentShareDirectory.shared.publish(entries, account: account,
                    cloudReady: loadedAccount == account, macReady: !state.isPaired || state.receivedLiveAgentHub)
            }
            .task(id: account) {
                loadedAccount = nil
                guard let account else { return }
                await agent.loadCloudDirectory()
                if !Task.isCancelled && agent.cloudDirectoryError == nil { loadedAccount = account }
            }
            .task(id: state.isPaired && state.connectionState == .connected ? state.pairedDesktopPubkey : nil) {
                if state.isPaired && state.connectionState == .connected && !state.receivedLiveAgentHub {
                    try? await state.sendAgentPayload(.agentRequest(.init(operation: .refresh)))
                }
            }
            .task(id: phase == .active ? account : nil) {
                guard phase == .active, let account else { return }
                await drain(account)
            }
            .onChange(of: state.receivedLiveAgentHub && state.connectionState == .connected) { _, ready in
                if ready && waitingForMac {
                    waitingForMac = false
                    failure = nil
                    attempt += 1
                }
            }
            .onChange(of: attempt) {
                if let account { Task { await drain(account) } }
            }
            .onChange(of: account) {
                failure = nil
                waitingForMac = false
                failedShare = nil
                status = nil
            }
            .overlay(alignment: .top) {
                if let status {
                    Text(status).font(.subheadline.weight(.medium)).padding()
                        .background(.regularMaterial, in: Capsule()).allowsHitTesting(false)
                }
            }
            .alert("Share Still Queued", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("Retry") { attempt += 1 }
                if let share = failedShare {
                    Button("Discard Share", role: .destructive) {
                        guard let account, share.recipient.account == ShareRecipient.key(account) else { return }
                        waitingForMac = false
                        Task {
                            do {
                                try await Self.remove(share.id)
                                failedShare = nil
                                MobileHaptics.buttonTap()
                                attempt += 1
                            } catch { failure = error.localizedDescription }
                        }
                    }
                }
                Button("Later", role: .cancel) { waitingForMac = false }
            } message: { Text(failure ?? "") }
    }

    private nonisolated static func remove(_ id: UUID) async throws {
        try FileManager.default.removeItem(at: AgentShareStore.shared().folder(id))
    }

    private func drain(_ account: String) async {
        guard phase == .active, Self.drainingAccounts.insert(account).inserted else { return }
        defer { Self.drainingAccounts.remove(account); status = nil }
        do {
            let pending = try await Task.detached { () throws -> [AgentShare] in
                let store: AgentShareStore
                do {
                    store = try AgentShareStore.shared()
                } catch ShareFailure.unavailable {
                    // Without the App Group (e.g. unsigned builds) we cannot establish
                    // that a share is queued. Retry discovery on the next activation.
                    return []
                }
                return try store.pending(account: ShareRecipient.key(account))
            }.value
            for share in pending {
                try Task.checkCancellation()
                guard self.account == account else { return }
                failedShare = share
                waitingForMac = false
                status = "Sending to \(share.recipient.name)…"
                try await deliver(share, account: account)
                try await Self.remove(share.id)
                failedShare = nil
                if self.account == account {
                    status = "Sent to \(share.recipient.name)"
                    MobileHaptics.connected()
                }
            }
            if !pending.isEmpty {
                failure = nil
                try? await Task.sleep(for: .seconds(2))
            }
        } catch {
            guard !Task.isCancelled, self.account == account else { return }
            waitingForMac = failedShare?.recipient.kind == .paired && state.isPaired
                && (!state.receivedLiveAgentHub || state.connectionState != .connected)
            let recipient = failedShare.map { "\($0.recipient.name) · \($0.recipient.source)\n\n" } ?? ""
            failure = recipient + error.localizedDescription
            MobileHaptics.connectionError()
        }
    }

    private func deliver(_ share: AgentShare, account: String) async throws {
        try share.validate()
        let folder = try AgentShareStore.shared().folder(share.id)
        let id = share.recipient.id
        let session = agent.cloudSession
        func checkAccount() throws {
            try Task.checkCancellation()
            guard self.account == account, agent.cloudSession == session else { throw ShareFailure.access }
        }
        try checkAccount()
        switch share.recipient.kind {
        case .paired:
            let peer = state.pairedDesktopPubkey
            guard let macAgent = state.agentHub.agents.first(where: {
                ShareDestination.paired($0, peer).id(account: account) == id
            }) else { throw ShareFailure.access }
            func checkAccess() throws {
                try checkAccount()
                guard state.isPaired, state.pairedDesktopPubkey == peer, state.connectionState == .connected,
                      state.receivedLiveAgentHub, let live = state.agentHub.agent(id: macAgent.id),
                      live.capacities?.contains("chat") != false else { throw ShareFailure.access }
            }
            try checkAccess()
            // Older hosts don't deduplicate unconfirmed submissions. Mark only
            // after file preparation and uploads, immediately before dispatch.
            func willSend() throws {
                try checkAccess()
                if state.agentHub.recognizesRepeatedMessages != true {
                    guard share.files.count <= 1 else {
                        throw MobileAgentRequestError.failed("Update RxCode on the Mac to share several files together.")
                    }
                    let marker = folder.appending(path: "attempted")
                    guard !FileManager.default.fileExists(atPath: marker.path) else {
                        throw MobileAgentRequestError.timedOut
                    }
                    try Data().write(to: marker, options: .withoutOverwriting)
                }
                if state.latestAgentResult?.clientRequestID == share.id, state.latestAgentResult?.ok == false {
                    state.latestAgentResult = nil
                }
            }
            if share.files.isEmpty {
                try willSend()
                _ = try await state.performAgentRequest(.init(clientRequestID: share.id, operation: .sendMessage,
                    agentID: macAgent.id, text: share.text))
            } else {
                let draft = MobileAgentAttachmentDraft()
                draft.files = try await Task.detached {
                    try share.files.map { file in
                        let data = try Data(contentsOf: folder.appending(path: file.id.uuidString), options: .mappedIfSafe)
                        return try MobileAgentAttachmentDraft.File(name: file.name, data: data)
                    }
                }.value
                try checkAccess()
                _ = try await draft.send(caption: share.text, to: macAgent, in: state, requestID: share.id, checkAccess: checkAccess, willSend: willSend)
            }
        case .runtime:
            func target() throws -> RemoteAgentContact {
                try checkAccount()
                guard let contact = RemoteAgents.contacts.first(where: {
                    $0.canChat && ShareDestination.runtime($0).id(account: account) == id
                }) else { throw ShareFailure.access }
                return contact
            }
            await RemoteAgents.refreshContacts()
            let contact = try target()
            if share.files.isEmpty {
                try await contact.receiveShare(share.text, id: share.id, files: [])
                return
            }
            func checkFiles() throws {
                guard RxAuthService.shared.user?.id == account else { throw ShareFailure.access }
                guard try target().acceptsSharedFiles else {
                    throw ShareFailure.textOnly
                }
            }
            // A restored directory never authorizes upload. Require a fresh status
            // and agent list on this specific paired runtime.
            try await contact.refreshAccess()
            try checkFiles()
            guard let token = await RxAuthService.shared.accessToken() else { throw ShareFailure.access }
            var references: [AgentAttachmentReference] = []
            do {
                for file in share.files {
                    let path = folder.appending(path: file.id.uuidString)
                    let bytes = try await Task.detached { try Data(contentsOf: path, options: .mappedIfSafe) }.value
                    try checkFiles()
                    let ref = try await AgentAttachmentTransfer.upload(bytes, filename: file.name, token: token) { _, _ in }
                    references.append(ref)
                }
                try checkFiles()
                let files = references.map {
                    RuntimeFileShare.File(ticket: $0.ticket, key: $0.key, filename: $0.filename, size: $0.size)
                }
                try await contact.receiveShare(share.text, id: share.id, files: files)
            } catch {
                for ref in references { await AgentAttachmentTransfer.discard(ref) }
                throw error
            }
            for ref in references { await AgentAttachmentTransfer.discard(ref) }
        case .cloud:
            try await agent.deliverCloudShare(share, folder: folder, checkAccess: checkAccount)
        }
    }
}
