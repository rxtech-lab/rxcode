import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Keep only the destination. The session resolves the latest
/// authorized run when it opens, including after a handoff to another device.
struct RuntimeSidebarDestination: Identifiable {
    let session: PairedRuntimeSession
    let workspace: UUID
    let conversation: UUID?
    var id: String { "\(session.machine.id)/\(workspace)/\(conversation?.uuidString ?? "new")" }
}

extension DesktopRuntimeThread {
    var destination: RuntimeSidebarDestination {
        .init(session: session, workspace: workspaceID, conversation: conversation.id)
    }
}

struct RuntimeThreadDetail: View {
    @Environment(AppState.self) private var appState
    let thread: RuntimeThreadSelection

    var body: some View {
        if let session = appState.core.runtimeHistory.sessions.first(where: { $0.machine.id == thread.machineID }) {
            let destination = RuntimeSidebarDestination(session: session, workspace: thread.workspaceID,
                                                        conversation: thread.conversationID)
            RuntimeThreadContent(destination: destination, onClose: nil)
                .id(destination.id)
        } else {
            ContentUnavailableView("Thread Unavailable", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct RuntimeSidebarChat: View {
    let destination: RuntimeSidebarDestination
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        RuntimeThreadContent(destination: destination, onClose: { dismiss() })
            .frame(minWidth: 560, idealWidth: 740, minHeight: 480, idealHeight: 660)
            .presentationSizing(.fitted)
    }
}

private struct RuntimeThreadContent: View {
    let destination: RuntimeSidebarDestination
    let onClose: (() -> Void)?
    @State private var loading = true

    var body: some View {
        PairedRuntimeChat(session: destination.session, workspaceID: destination.workspace,
                          runID: destination.conversation, loading: loading, onClose: onClose)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ClaudeTheme.background)
            .appThemeForeground()
            .task {
                await destination.session.refresh()
                loading = false
            }
    }
}

struct RuntimeSidebarProjects: View {
    let projects: [DesktopRuntimeProject]
    let open: (RuntimeSidebarDestination) -> Void
    @State private var collapsed: Set<String> = []
    @State private var expandedHistory: Set<String> = []

    var body: some View {
        let hosts = Dictionary(grouping: projects) { $0.session.machine.id }
        ForEach(hosts.keys.sorted(), id: \.self) { key in
            if let group = hosts[key], let session = group.first?.session {
                HStack(spacing: 6) {
                    Label(session.machine.name, systemImage: "server.rack").lineLimit(1)
                    Spacer()
                    if !session.isOnline { Image(systemName: "network.slash").help("Offline") }
                }
                .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textTertiary)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 4)

                ForEach(group) { project in
                    folderRow(project)
                    if !collapsed.contains(project.id) {
                        let all = expandedHistory.contains(project.id)
                        ForEach(project.threads.prefix(all ? project.threads.count : 6)) { thread in
                            RuntimeSidebarThreadRow(thread: thread, showMachine: false) {
                                open(thread.destination)
                            }
                        }
                        if project.threads.count > 6 {
                            Button {
                                if all { expandedHistory.remove(project.id) }
                                else { expandedHistory.insert(project.id) }
                            } label: {
                                Label(all ? "Show fewer" : "Show more", systemImage: all ? "chevron.up" : "chevron.down")
                                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                                    .foregroundStyle(ClaudeTheme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 28)
                            .padding(.vertical, 6)
                        }
                    }
                }
            }
        }
    }

    private func folderRow(_ project: DesktopRuntimeProject) -> some View {
        let isCollapsed = collapsed.contains(project.id)
        return HStack(spacing: 8) {
            Button {
                if isCollapsed { collapsed.remove(project.id) } else { collapsed.insert(project.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: ClaudeTheme.size(9), weight: .semibold))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    Image(systemName: isCollapsed ? "folder" : "folder.fill")
                    Text(project.workspace.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .help(project.workspace.path)
            Button {
                open(.init(session: project.session, workspace: project.workspace.id, conversation: nil))
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .disabled(!project.session.canStartThread)
            .accessibilityLabel("New Chat")
            .help("New Chat")
        }
        .buttonStyle(.plain)
        .foregroundStyle(ClaudeTheme.textSecondary)
        .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
        .padding(.horizontal, 16)
    }
}

struct RuntimeSidebarThreadRow: View {
    @Environment(WindowState.self) private var windowState
    let thread: DesktopRuntimeThread
    let showMachine: Bool
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let selected = windowState.sidebarTreeSelection == .thread(thread.id)
        let machine = thread.session.machine.name
        let title = ChatSession.stripAttachmentMarkers(from: thread.conversation.title)
        Button(action: open) {
            HStack(spacing: 6) {
                RemoteRuntimeIcon()
                Text(title.isEmpty ? ChatSession.defaultTitle : title)
                    .font(.system(size: ClaudeTheme.size(13)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showMachine {
                    Text(machine)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .lineLimit(1)
                        .frame(maxWidth: 72, alignment: .trailing)
                }
                if thread.conversation.latest.phase == .interrupted {
                    Image(systemName: "pause.circle").foregroundStyle(ClaudeTheme.statusWarning)
                        .accessibilityLabel("Interrupted")
                } else if thread.status != .idle {
                    StatusBadgeDot(status: thread.status)
                }
            }
            .padding(.leading, 18)
            .padding(.trailing, 10)
            .padding(.vertical, 7)
            .background(selected ? ClaudeTheme.accentSubtle : (hovered ? ClaudeTheme.surfaceSecondary.opacity(0.45) : .clear),
                        in: RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .padding(.horizontal, 8)
        .padding(.vertical, 1)
        .help("\(title) · \(machine)")
        .onHover { hovered = $0 }
    }
}
