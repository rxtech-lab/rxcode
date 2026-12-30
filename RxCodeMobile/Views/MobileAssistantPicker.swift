import SwiftUI

/// Every personal chat uses the same leading controls, whether selected in
/// place or pushed onto a navigation stack.
struct MobileAgentToolbar<Title: View>: ToolbarContent {
    let onBack: () -> Void
    @ViewBuilder let title: () -> Title

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            MobileAgentBackButton(onBack: onBack)
        }
        ToolbarItem(placement: .topBarLeading) { title() }
            .sharedBackgroundVisibility(.hidden)
    }
}

struct MobileAgentBackButton: View {
    let onBack: () -> Void

    var body: some View {
        Button("Back to Agents", systemImage: "chevron.backward", action: onBack)
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("assistant-picker")
    }
}

struct MobileAgentTitleButton<Avatar: View>: View {
    let name: String
    let onOpen: () -> Void
    @ViewBuilder let avatar: () -> Avatar

    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            onOpen()
        } label: {
            HStack(spacing: 6) {
                avatar()
                Text(name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Agent settings")
        .accessibilityValue(name)
        .accessibilityIdentifier("agent-actions-menu")
    }
}
