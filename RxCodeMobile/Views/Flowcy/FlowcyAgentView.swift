import AgentManagementUI
import RxAgentManagement
import RxCodeCore
import RxCodeChatKit
import RxCodeSync
import SwiftUI

struct FlowcyAgentView: View {
    enum Destination: Hashable {
        case conversation(CloudConversation)
        case earlier(UUID)
        case remote(String)
    }

    private enum Creation: String, Identifiable {
        case agent, group
        var id: Self { self }
    }

    @Environment(FlowcyAgentState.self) private var agent
    @Environment(\.scenePhase) private var scenePhase
    let macAgents: [AgentHubAgent]
    let remoteAgents: [RemoteAgentContact]
    let desktopName: String?
    let onSelectMac: (UUID) -> Void
    let onNewAgent: () -> Void
    let onOpen: (Destination) -> Void

    private var matchingMacAgents: [AgentHubAgent] {
        macAgents.filter { query.isEmpty || $0.profile.displayName.localizedStandardContains(query) }
    }

    private var matchingRemoteAgents: [RemoteAgentContact] {
        remoteAgents.filter {
            query.isEmpty || $0.name.localizedStandardContains(query) || $0.machineName.localizedStandardContains(query)
        }
    }

    private var hasRuntime: Bool { desktopName != nil || !RemoteAgents.machines.isEmpty }

    @State private var creation: Creation?
    @State private var afterCreation: (() -> Void)?
    @State private var search = ""
    @State private var action = FlowcyCloudAction()

    private var needsAvatarRefresh: Bool {
        scenePhase == .active && agent.cloudContacts.contains { ["queued", "generating"].contains($0.avatarStatus) }
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var contacts: [CloudAgentContact] {
        agent.cloudContacts.filter { contact in
            query.isEmpty || [contact.name, contact.slug, contact.bio, contact.mailbox?.address]
                .contains { $0?.localizedStandardContains(query) == true }
        }
    }

    private var groups: [CloudConversation] {
        agent.cloudGroups.filter { group in
            query.isEmpty || group.mobileTitle.localizedStandardContains(query)
                || group.agentMembers.contains { $0.name.localizedStandardContains(query) }
        }
    }

    private var earlierChats: [FlowcyConversation] {
        agent.earlierChats.filter { query.isEmpty || $0.displayTitle.localizedStandardContains(query) }
    }

    var body: some View {
        Group {
            if macAgents.isEmpty && remoteAgents.isEmpty && agent.cloudContacts.isEmpty
                && agent.cloudGroups.isEmpty && agent.earlierChats.isEmpty {
                emptyDirectory
            } else if matchingMacAgents.isEmpty && matchingRemoteAgents.isEmpty && contacts.isEmpty
                && groups.isEmpty && earlierChats.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                directory
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Agents")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Search agents and chats")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("New Group Chat", systemImage: "person.3") { startCreation(.group) }
                    .disabled(agent.cloudContacts.isEmpty)
                if hasRuntime {
                    Menu("New Agent", systemImage: "plus") {
                        newAgentButton
                        Button("New Cloud Agent", systemImage: "cloud") { startCreation(.agent) }
                            .accessibilityIdentifier("new-cloud-agent")
                    }
                    .stableMenu(for: desktopName)
                } else {
                    Button("New Cloud Agent", systemImage: "plus") { startCreation(.agent) }
                        .accessibilityIdentifier("new-cloud-agent")
                }
            }
        }
        .sheet(item: $creation, onDismiss: {
            let next = afterCreation
            afterCreation = nil
            next?()
        }) { creation in
            switch creation {
            case .agent:
                FlowcyNewCloudAgentSheet { contact in
                    afterCreation = { open(contact) }
                }
                .mobileSheetPresentation([.large])
            case .group:
                FlowcyNewCloudGroupSheet { group in
                    afterCreation = { onOpen(.conversation(group)) }
                }
                .mobileSheetPresentation([.large])
            }
        }
        .task(id: needsAvatarRefresh) {
            guard needsAvatarRefresh else { return }
            while !Task.isCancelled && needsAvatarRefresh {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await agent.loadCloudDirectory()
            }
        }
        .onChange(of: agent.activeAccountID) {
            creation = nil
            search = ""
            afterCreation = nil
            action = FlowcyCloudAction()
        }
        .flowcyCloudFeedback(action)
    }

    private var newAgentButton: some View {
        Button("New Agent", systemImage: "person.badge.plus") {
            MobileHaptics.buttonTap()
            search = ""
            onNewAgent()
        }
        .accessibilityIdentifier("new-runtime-agent")
    }

    @ViewBuilder
    private var emptyDirectory: some View {
        if agent.cloudDirectoryLoading {
            ProgressView("Loading cloud agents…")
        } else if let error = agent.cloudDirectoryError {
            ContentUnavailableView {
                Label("Could Not Load Cloud Agents", systemImage: "cloud.slash")
            } description: {
                Text(error)
            } actions: {
                Button("Retry", action: reload)
            }
        } else {
            ContentUnavailableView {
                Label("No Agents", systemImage: "person.crop.circle.badge.plus")
            } description: {
                Text("Create an agent to start a conversation.")
            } actions: {
                if hasRuntime { newAgentButton }
                Button("New Cloud Agent") { startCreation(.agent) }
            }
        }
    }

    private var directory: some View {
        List {
            if let error = agent.cloudDirectoryError {
                Section {
                    Button(action: reload) {
                        Label("Retry Loading Cloud Agents", systemImage: "arrow.clockwise")
                    }
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !matchingMacAgents.isEmpty || !matchingRemoteAgents.isEmpty || !contacts.isEmpty {
                Section {
                    ForEach(matchingMacAgents) { item in
                        AgentRow(host: .paired(item, desktopName)) { onSelectMac(item.id) }
                    }
                    ForEach(matchingRemoteAgents) { contact in
                        AgentRow(host: .runtime(contact)) {
                            MobileHaptics.buttonTap()
                            onOpen(.remote(contact.id))
                        }
                        .accessibilityIdentifier("remote-agent-\(contact.id)")
                    }
                    ForEach(contacts) { contact in
                        HStack {
                            Button {
                                open(contact)
                            } label: {
                                FlowcyCloudContactRow(contact: contact, conversation: agent.directConversation(for: contact))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("cloud-agent-\(contact.id)")
                            if contact.avatarStatus == "failed" && contact.allows(.editAgent) {
                                Button("Retry", systemImage: "arrow.clockwise") {
                                    action.run("Queuing portrait…") { try await agent.retryCloudAvatar(for: contact) }
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Retry portrait for \(contact.name)")
                            }
                        }
                    }
                }
            }
            if !groups.isEmpty {
                Section("Group Chats") {
                    ForEach(groups) { group in
                        Button {
                            MobileHaptics.buttonTap()
                            onOpen(.conversation(group))
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.2")
                                    .foregroundStyle(.tint)
                                    .frame(width: 44, height: 44)
                                    .background(.tint.opacity(0.12), in: Circle())
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(group.mobileTitle).font(.headline)
                                    Text(group.agentMembers.map(\.name).joined(separator: ", "))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("flowcy-cloud-group-\(group.id)")
                    }
                }
            }
            if !earlierChats.isEmpty {
                Section("Earlier chats") {
                    ForEach(earlierChats) { conversation in
                        Button {
                            MobileHaptics.buttonTap()
                            onOpen(.earlier(conversation.id))
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(conversation.displayTitle).foregroundStyle(.primary)
                                Text(conversation.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .accessibilityIdentifier("flowcy-earlier-chats")
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("assistant-picker-list")
        .refreshable {
            async let remote: Void = RemoteAgents.refreshContacts()
            await agent.loadCloudDirectory()
            await remote
        }
    }

    /// Only Mac sessions prefetch the paired history cache. Runtime contacts
    /// load their own journal, even if a profile was copied from this Mac.
    struct AgentRow: View {
        enum Host {
            case paired(AgentHubAgent, String?)
            case runtime(RemoteAgentContact)
        }

        @EnvironmentObject private var state: MobileAppState
        let host: Host
        let onSelect: () -> Void
        @State private var cached: (MobileAppState.AgentHistoryKey, MobileAgentHistory)?

        var body: some View {
            switch host {
            case .paired(let agent, let desktop):
                row(.init(agent: agent, state: state), origin: "Local", subtitle: desktop,
                    key: state.agentHistoryKey(for: agent.id))
            case .runtime(let contact):
                row(.init(contact: contact, activity: .idle), origin: "Remote", subtitle: contact.subtitle, key: nil)
            }
        }

        private func row(_ identity: MobileAgentIdentity, origin: LocalizedStringKey, subtitle: String?,
                         key: MobileAppState.AgentHistoryKey?) -> some View {
            Button {
                if let key, let cached, cached.0 == key {
                    state.restoreAgentHistory(cached.1, for: key)
                }
                onSelect()
            } label: {
                MobileAgentDirectoryRow(name: identity.profile.displayName, origin: origin, subtitle: subtitle) {
                    identity.avatar.resized(to: 44).clipShape(Circle())
                } trailing: { EmptyView() } detail: { EmptyView() }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(identity.profile.displayName)
            .accessibilityValue(subtitle ?? "")
            .task(id: key) {
                cached = nil
                guard let key, let history = await state.agentHistoryCache.load(
                    MobileAgentHistory.self, peer: key.peer, session: key.session
                ), !Task.isCancelled else { return }
                cached = (key, history)
            }
        }
    }

    private func open(_ contact: CloudAgentContact) {
        action.run("Opening chat…") {
            let conversation = try await agent.openCloudContact(contact)
            onOpen(.conversation(conversation))
        }
    }

    private func reload() {
        MobileHaptics.buttonTap()
        Task { await agent.loadCloudDirectory() }
    }

    private func startCreation(_ type: Creation) {
        MobileHaptics.buttonTap()
        search = ""
        creation = type
    }
}

struct FlowcyCloudContactRow: View {
    @Environment(FlowcyAgentState.self) private var agent
    let contact: CloudAgentContact
    var conversation: CloudConversation?

    private var lastMessageDate: Date? {
        guard let timestamp = conversation?.lastMessageAt else { return nil }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return (try? fractional.parse(timestamp)) ?? (try? Date.ISO8601FormatStyle().parse(timestamp))
    }

    var body: some View {
        MobileAgentDirectoryRow(name: contact.name, origin: "Cloud",
                                subtitle: contact.mailbox?.address ?? contact.bio ?? "@\(contact.slug)") {
            AgentManagementUI.AgentAvatarView(
                avatar: contact.managedAgent(api: agent.cloudTransport as? CloudAgentClient).avatar,
                size: 44, animated: false, status: contact.status == "active" ? .green : nil
            )
        } trailing: {
            if let date = lastMessageDate {
                Text(Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
                     : date.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } detail: {
            if contact.status == "paused" { Text("Paused").font(.caption).foregroundStyle(.secondary) }
            if let mailbox = contact.mailbox, mailbox.status != "active" {
                Text(mailbox.status.replacingOccurrences(of: "_", with: " ").capitalized)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct MobileAgentDirectoryRow<Face: View, Trailing: View, Detail: View>: View {
    let name: String
    let origin: LocalizedStringKey
    let subtitle: String?
    @ViewBuilder let face: () -> Face
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        HStack(spacing: 12) {
            face()
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(name).font(.headline).lineLimit(1)
                    Text(origin)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.tint.opacity(0.12), in: Capsule())
                        .fixedSize()
                    Spacer(minLength: 4)
                    trailing()
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                detail()
            }
        }
        .padding(.vertical, 3)
    }
}

@MainActor @Observable
final class FlowcyCloudAction {
    private(set) var status: LocalizedStringKey?
    var error: String?

    func run(_ status: LocalizedStringKey, operation: @escaping () async throws -> Void) {
        guard self.status == nil else { return }
        MobileHaptics.buttonTap()
        self.status = status
        Task {
            defer { self.status = nil }
            do {
                try await operation()
                MobileHaptics.connected()
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
                MobileHaptics.connectionError()
            }
        }
    }
}

extension View {
    func flowcyCloudFeedback(_ action: FlowcyCloudAction) -> some View {
        disabled(action.status != nil)
            .overlay {
                if let status = action.status {
                    ProgressView(status)
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert("Could Not Complete Action", isPresented: Binding(
                get: { action.error != nil }, set: { if !$0 { action.error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(action.error ?? "")
            }
    }
}

extension CloudConversation {
    var agentMembers: [CloudConversationMember] {
        members.filter { $0.memberType == "agent" }
    }

    var mobileTitle: String {
        title ?? agentMembers.first?.name ?? String(localized: "Cloud Chat")
    }
}
