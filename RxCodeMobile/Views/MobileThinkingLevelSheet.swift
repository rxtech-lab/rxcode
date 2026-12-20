import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileThinkingControl: View {
    let levels: [ReasoningLevel]
    @Binding var selection: String?
    let settingsEffort: String?

    var body: some View {
        let inherited = levels.first { $0.id == settingsEffort }
        let fallback = inherited.map { String(localized: "Settings (\($0.displayName))") }
            ?? String(localized: "Agent default")
        VStack(spacing: 2) {
            ThinkingLevelSlider(levels: levels, selection: $selection, settingsEffort: settingsEffort,
                                defaultTitle: fallback) { title, tint in
                HStack {
                    Text("Thinking").font(.headline)
                    Spacer()
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                    Button("Reset thinking level", systemImage: "arrow.counterclockwise") {
                        MobileHaptics.buttonTap()
                        selection = nil
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(selection == nil)
                    .accessibilityIdentifier("composer-effort-reset")
                }
            }
            if levels.count > 1 {
                HStack {
                    Text(levels.first?.displayName ?? "")
                    Spacer()
                    Text(levels.last?.displayName ?? "")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if let detail = levels.first(where: { $0.id == (selection ?? settingsEffort) })?.levelDescription,
               !detail.isEmpty {
                Text(detail).font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
        }
        .padding(.vertical, 6)
    }
}

struct MobileThinkingLevelSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var state: MobileAppState
    let levels: [ReasoningLevel]
    @State private var selection: String?
    let onSelect: (String?) -> Void

    init(levels: [ReasoningLevel], selected: String?, onSelect: @escaping (String?) -> Void) {
        self.levels = levels
        _selection = State(initialValue: selected)
        self.onSelect = onSelect
    }

    var body: some View {
        NavigationStack {
            Form {
                MobileThinkingControl(levels: levels, selection: $selection, settingsEffort: state.desktopSettings?.selectedEffort)
            }
            .navigationTitle("Thinking Level")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        MobileHaptics.buttonTap()
                        onSelect(selection)
                        dismiss()
                    }
                    .accessibilityIdentifier("thinking-done")
                }
            }
        }
        .mobileSheetPresentation([.medium, .large])
    }
}
