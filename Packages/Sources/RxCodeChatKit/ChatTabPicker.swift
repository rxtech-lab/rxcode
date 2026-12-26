#if os(macOS)
import RxCodeCore
import SwiftUI

/// SwiftUI's macOS segmented picker can synchronously query the hosting view's
/// accessibility tree during layout as a streaming transcript changes.
public struct ChatTabPicker: View {
    private let title: String
    private let labels: [String]
    @Binding private var selection: Int

    public init(_ title: String, labels: [String], selection: Binding<Int>) {
        self.title = title
        self.labels = labels
        self._selection = selection
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 2) {
                ForEach(labels.indices, id: \.self) { index in
                    let selected = index == selection
                    Button {
                        selection = index
                    } label: {
                        Text(verbatim: labels[index])
                            .font(.callout.weight(.medium))
                            .fixedSize()
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .foregroundStyle(selected ? ClaudeTheme.textOnAccent : ClaudeTheme.textPrimary)
                            .background(selected ? ClaudeTheme.accent : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(2)
            .background(ClaudeTheme.surfaceTertiary, in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)

            Picker(title, selection: $selection) {
                ForEach(labels.indices, id: \.self) { index in
                    Text(verbatim: labels[index]).tag(index)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }
}
#endif
