import AgentManagementUI
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Direct chats share one navigation surface. Group conversations have a separate membership menu.
struct DesktopAgentHeader<Badge: View>: View {
    let agent: any AgentInterface
    @Binding var sidebarVisible: Bool
    let subtitle: String?
    let pose: AvatarPose
    let tint: Color
    var status: Color?
    var selection: AgentCapacity? = .chat
    var showsMemorySettings = false
    var reconnecting = false
    var additionalActions: AnyView? = nil
    var count: (AgentCapacity) -> Int = { _ in 0 }
    @ViewBuilder let badge: () -> Badge

    var body: some View {
        AgentPageHeader(sidebarVisible: $sidebarVisible) {
            HStack(spacing: 10) {
                AgentEditAvatar(agent, size: 40, pose: pose, tint: tint, status: status)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(agent.name)
                            .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .lineLimit(1)
                        badge()
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        } trailing: {
            HStack(spacing: 6) {
                if reconnecting {
                    Label("Reconnecting…", systemImage: "arrow.trianglehead.clockwise").font(.caption)
                }
                if agent.supports(.events) {
                    let followed = count(.events)
                    Button { agent.perform(.events) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: AgentCapacity.events.presentation.symbol)
                            countBadge(followed, background: ClaudeTheme.surfaceSecondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .fixedSize()
                    .disabled(!agent.enabled(.events))
                    .help("Events")
                    .accessibilityLabel("Events")
                    .accessibilityValue(Text("\(followed)"))
                    .accessibilityIdentifier("agent-events")
                    Divider().frame(height: 16).padding(.horizontal, 4)
                }
                if agent.supports(.voiceChat) {
                    Button("Voice Chat", systemImage: "phone", action: agent.startVoiceChat)
                        .disabled(!agent.enabled(.voiceChat))
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("agent-voice-call")
                }
                if pose == .working && agent.supports(.stop) {
                    Button("Stop", systemImage: "stop.circle", action: agent.stopExchange)
                        .disabled(!agent.enabled(.stop))
                }
                let sections: [AgentSection] = [.agent, .resources, .conversation, .management]
                if additionalActions != nil || sections.contains(where: { !agent.actions(in: $0).isEmpty }) {
                    Menu {
                        AgentActionList(agent, sections: [.agent])
                        additionalActions
                        if showsMemorySettings && agent.supports(.memory) { AgentMemorySettingsLink() }
                        AgentActionList(agent, sections: [.resources, .conversation, .management])
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Agent actions")
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: ClaudeTheme.size(14)))
            .foregroundStyle(ClaudeTheme.textSecondary)
        }
        let workspace = agent.actions(in: .workspace).filter { $0 != .events }
        if workspace.contains(where: { $0 != .chat }) {
            let primary = workspace.filter { [.chat, .subagents, .activity].contains($0) }
            let managed = workspace.filter { !primary.contains($0) }
            ClaudeThemeDivider()
            ViewThatFits(in: .horizontal) {
                tabs(primary, managed: managed)
                ScrollView(.horizontal) { tabs(primary, managed: managed) }
            }
        }
    }

    private func tabs(_ primary: [AgentCapacity], managed: [AgentCapacity]) -> some View {
        HStack(spacing: 4) {
            ForEach(primary) { feature in
                Button { agent.perform(feature) } label: {
                    tabLabel(selected: selection == feature) {
                        Image(systemName: feature.presentation.symbol)
                        Text(LocalizedStringKey(feature.presentation.title))
                        countBadge(count(feature), background: ClaudeTheme.accent.opacity(0.18))
                    }
                }
                .buttonStyle(.plain)
                .disabled(!agent.enabled(feature))
                .accessibilityAddTraits(selection == feature ? .isSelected : [])
                .accessibilityIdentifier("agent-\(feature.rawValue)")
            }
            if !managed.isEmpty {
                if !primary.isEmpty { Divider().frame(height: 15).padding(.horizontal, 4) }
                manageMenu(managed)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func manageMenu(_ features: [AgentCapacity]) -> some View {
        let active = features.first { $0 == selection }
        return Menu {
            ForEach(features) { feature in
                Button { agent.perform(feature) } label: {
                    Label(LocalizedStringKey(feature.presentation.title), systemImage: feature.presentation.symbol)
                }
                .labelStyle(.titleAndIcon)
                .badge(count(feature))
                .disabled(!agent.enabled(feature))
                .accessibilityIdentifier("agent-\(feature.rawValue)")
            }
        } label: {
            tabLabel(selected: active != nil) {
                if let active {
                    Text(LocalizedStringKey(active.presentation.title))
                } else {
                    Text("Manage")
                }
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityIdentifier("agent-manage")
    }

    private func tabLabel(selected: Bool, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 5, content: content)
            .font(.system(size: ClaudeTheme.size(12), weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? ClaudeTheme.textPrimary : ClaudeTheme.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minWidth: 64)
            .fixedSize(horizontal: true, vertical: false)
            .background(Capsule().fill(selected ? ClaudeTheme.surfaceSecondary : .clear))
            .contentShape(Capsule())
    }

    @ViewBuilder
    private func countBadge(_ count: Int, background: Color) -> some View {
        if count > 0 {
            Text("\(count)")
                .font(.system(size: ClaudeTheme.size(10), weight: .semibold).monospacedDigit())
                .padding(.horizontal, 5)
                .background(Capsule().fill(background))
        }
    }
}
