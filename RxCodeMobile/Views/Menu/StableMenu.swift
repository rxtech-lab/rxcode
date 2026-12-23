import SwiftUI

nonisolated private struct StableMenu<Content: View, each Input: Equatable>: View, Equatable {
    let content: Content
    let inputs: (repeat each Input)

    static func == (lhs: Self, rhs: Self) -> Bool {
        for (left, right) in repeat (each lhs.inputs, each rhs.inputs) {
            if left != right { return false }
        }
        return true
    }

    @MainActor var body: some View { content }
}

extension View {
    /// Keep a native menu mounted when its parent refreshes during a stream.
    /// Include every value that affects the choices, label or action target.
    func stableMenu<each Input: Equatable>(for inputs: repeat each Input) -> some View {
        StableMenu(content: self, inputs: (repeat each inputs)).equatable()
    }
}

/// A scrollable dropdown owns its presented content. A native Menu can rebuild
/// its UIKit rows during an ancestor refresh even when its inputs compare equal.
struct MobileActionMenu<Content: View, Label: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Label

    private struct Presentation: Identifiable {
        let id = UUID()
        let rows: Content
    }

    @State private var presentation: Presentation?
    @State private var pendingAction: (() -> Void)?

    var body: some View {
        Button {
            MobileHaptics.buttonTap()
            presentation = Presentation(rows: content())
        } label: {
            label()
        }
        .popover(item: $presentation) { menu in
            MobileActionList(rows: menu.rows) { action in
                pendingAction = action
                presentation = nil
            }
            .presentationCompactAdaptation(.popover)
            .onDisappear {
                // A command may present another sheet or confirmation.
                let action = pendingAction
                pendingAction = nil
                action?()
            }
        }
    }
}

private struct MobileActionList<Rows: View>: View {
    let rows: Rows
    let select: (@escaping () -> Void) -> Void
    @State private var height: CGFloat = 400

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                rows
            }
            .buttonStyle(MenuActionStyle(select: select))
            .labelStyle(.titleAndIcon)
            .font(.body)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 300, height: min(height, 420))
        .accessibilityIdentifier("mobile-action-list")
    }
}

private struct MenuActionStyle: PrimitiveButtonStyle {
    let select: (@escaping () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            select { configuration.trigger() }
        } label: {
            configuration.label
                .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
