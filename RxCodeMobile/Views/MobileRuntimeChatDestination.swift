import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The regular workspace, task cards and the machine settings history all use
/// this destination. An old run link resolves before the chat gets its identity.
struct MobileRuntimeChatDestination: View {
    @EnvironmentObject private var state: MobileAppState
    let session: PairedRuntimeSession
    var workspaceID: UUID?
    var runID: UUID?
    var task: ProjectTask?
    @State private var draftID = UUID()
    @State private var source: MobileRuntimeChatSource?

    var body: some View {
        let conversation = runID.flatMap { session.projectConversation(for: $0) }
        let project = workspaceID ?? conversation?.latest.submission.workspace
        if state.runtimeSession === session, let project, session.isPaired,
           session.status?.allows(.conversations) == true,
           session.folders.contains(where: { $0.id == project }),
           runID == nil || conversation?.latest.submission.workspace == project,
           task == nil || task?.projectId == project {
            let key = conversation?.id ?? draftID
            Group {
                if let source, source.session === session, source.workspaceID == project,
                   conversation == nil || conversation?.id == source.conversationID, source.hasAccess {
                    MobileChatView(sessionID: key.uuidString, runtimeChat: source)
                        .id("\(source.peer)/\(key)")
                        .onChange(of: source.conversationID) { _, id in
                            if let id { state.runtimeChats[id] = source }
                        }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: key) {
                let chat = state.runtimeChats[key] ?? MobileRuntimeChatSource(
                    session: session, workspaceID: project, conversation: conversation, task: task)
                if conversation != nil { state.runtimeChats[key] = chat }
                source = chat
            }
        } else {
            ContentUnavailableView("Thread Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right",
                description: Text("Check your project and conversation access on \(session.machine.name)."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Machine settings may be opened without a workspace, or while another
/// machine is selected. Keep the resulting chat out of that workspace's state.
struct MobileRuntimeHistoryChat: View {
    @State private var state: MobileAppState
    let workspaceID: UUID
    let runID: UUID?
    let task: ProjectTask?

    init(session: PairedRuntimeSession, workspaceID: UUID, runID: UUID?, task: ProjectTask?) {
        _state = State(initialValue: MobileAppState(runtimeSession: session))
        self.workspaceID = workspaceID
        self.runID = runID
        self.task = task
    }

    var body: some View {
        if let session = state.runtimeSession {
            Group {
                if session.hasLoaded {
                    MobileRuntimeChatDestination(session: session, workspaceID: workspaceID, runID: runID, task: task)
                } else if let error = session.error {
                    ContentUnavailableView("Thread Unavailable", systemImage: "network.slash", description: Text(error))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("Loading conversation…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .environmentObject(state)
            .onChange(of: session.revision, initial: true) { state.applyRuntimeProjects(session) }
            .task {
                while !Task.isCancelled, session.isPaired {
                    await session.refresh()
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                }
            }
        }
    }
}

struct MobileRuntimeThreadMenu: View {
    let chat: MobileRuntimeChatSource
    @State private var files = false
    @State private var changes = false
    @State private var github = false

    private var githubProject: RuntimeWorkspace? {
        guard chat.session.status?.allows(.githubAccess) == true else { return nil }
        return chat.session.folders.first { $0.id == chat.workspaceID && $0.githubRepository != nil }
    }

    var body: some View {
        MobileActionMenu {
            Button("Files", systemImage: "folder") { files = true }
            Button("Workspace Changes", systemImage: "plus.forwardslash.minus") { changes = true }
            if githubProject != nil {
                Button("GitHub Access", systemImage: "key") {
                    MobileHaptics.buttonTap()
                    github = true
                }
            }
            if chat.conversationID == nil, !chat.session.agents.isEmpty {
                Picker("Run As", selection: Binding(get: { chat.selectedAgentID }, set: { id in
                    MobileHaptics.buttonTap()
                    chat.runAs(id)
                })) {
                    Text("Coding Agent").tag(nil as UUID?)
                    ForEach(chat.session.agents) { agent in
                        Text(agent.name).tag(Optional(agent.id))
                    }
                }
                .disabled(!chat.available || chat.retry != nil)
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Thread actions")
        .disabled(!chat.hasAccess)
        .sheet(isPresented: $github) {
            if let githubProject {
                RuntimeGitHubAccessSheet(workspace: githubProject, machine: chat.session.machine.name) { command in
                    let reply = try await chat.session.request(command)
                    await chat.session.refresh(includeAgents: false)
                    return reply
                }
                .mobileSheetPresentation([.large])
            }
        }
        .sheet(isPresented: $files) {
            NavigationStack {
                chat.session.files(in: chat.workspaceID)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { files = false } } }
            }
            .mobileSheetPresentation([.large])
        }
        .sheet(isPresented: $changes) {
            MobileRuntimeChanges(chat: chat).mobileSheetPresentation([.large])
        }
    }
}

private struct MobileRuntimeChanges: View {
    @Environment(\.dismiss) private var dismiss
    let chat: MobileRuntimeChatSource
    @State private var changes: String?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if let changes, !changes.isEmpty {
                    ScrollView {
                        Text(verbatim: changes).font(.body.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                } else if let failure {
                    ContentUnavailableView("Changes Unavailable", systemImage: "exclamationmark.triangle",
                                           description: Text(failure))
                } else if changes != nil {
                    ContentUnavailableView("No Changes", systemImage: "checkmark.circle")
                } else {
                    ProgressView("Loading changes…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Workspace Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                guard chat.hasAccess else { return }
                do {
                    let result = try await chat.session.request(.changes(chat.workspaceID))
                    guard chat.hasAccess else { return }
                    changes = String(decoding: result.data ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                } catch { failure = error.localizedDescription }
            }
        }
    }
}

struct MobileRuntimeModelButton: View {
    let chat: MobileRuntimeChatSource
    @State private var picker: MobileModelPickerSnapshot?

    private var title: String {
        if let agent = chat.session.agents.first(where: { $0.id == chat.selectedAgentID }) { return agent.name }
        guard let selection = chat.selection else { return String(localized: "Choose Model") }
        return chat.modelSections.lazy.flatMap(\.models).first { $0.id == selection.id }?.displayName
            ?? selection.model ?? selection.client.name
    }

    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            picker = .init(selectedProvider: .remote, selectedModelID: chat.selection?.id, showsRuntimePicker: false)
        } label: {
            HStack(spacing: 6) {
                Text(title).truncationMode(.middle)
                if chat.canChangeModel {
                    Image(systemName: "chevron.up").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(minHeight: 34)
            .glassEffect(.regular.interactive(), in: .capsule)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!chat.canChangeModel)
        .accessibilityIdentifier("chat-model-controls")
        .sheet(item: $picker) { snapshot in
            MobileModelPicker(snapshot: snapshot, sections: chat.modelSections) { chat.chooseModel($0.id) }
                .mobileSheetPresentation([.large])
                .task { await chat.session.loadModels() }
        }
    }
}

struct MobileRuntimeChatStatus: View {
    @Environment(\.workspaceReconnecting) private var reconnecting
    let chat: MobileRuntimeChatSource

    var body: some View {
        Group {
            if chat.busy {
                ProgressView().controlSize(.small)
            } else if chat.retry != nil {
                Button("Retry Message", systemImage: "arrow.clockwise") {
                    MobileHaptics.buttonTap()
                    Task { await chat.retryDelivery() }
                }
                .buttonStyle(.glass)
            } else if chat.offline || !chat.session.isOnline {
                if RemoteAgents.showsReconnectStatus && !reconnecting {
                    Label("Reconnecting…", systemImage: "network.slash")
                }
            } else if chat.latest?.pending != nil, chat.permissions.isEmpty {
                Label("Waiting for an authorized device to respond.", systemImage: "hand.raised")
            } else if let latest = chat.latest, latest.session == nil, !latest.phase.active {
                Label("Start a new thread to continue. The agent didn’t return a session.", systemImage: "exclamationmark.triangle")
            } else if let provider = chat.selection?.client, chat.session.status?.installed.contains(provider) != true {
                Label("Install \(provider.name) on this runtime to continue.", systemImage: "exclamationmark.triangle")
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .font(.footnote)
        .alert("Runtime Request Failed", isPresented: Binding(
            get: { chat.error != nil }, set: { if !$0 { chat.error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(chat.error ?? "") }
    }
}
