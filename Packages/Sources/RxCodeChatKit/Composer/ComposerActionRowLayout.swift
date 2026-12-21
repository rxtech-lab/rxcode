#if os(macOS)
import SwiftUI

struct ComposerExpandedWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Measures the action row's unconstrained (expanded) horizontal width without
/// duplicating its interactive controls or affecting its laid-out geometry.
struct ComposerActionRowIdealWidthLayout: Layout {
    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let row = subviews.first else { return .zero }
        return row.sizeThatFits(proposal)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let row = subviews.first else { return }
        row.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        if subviews.count > 1 {
            let idealWidth = row.sizeThatFits(
                ProposedViewSize(width: nil, height: bounds.height)
            ).width
            subviews[1].place(
                at: bounds.origin,
                proposal: ProposedViewSize(width: idealWidth, height: 0)
            )
        }
    }
}
#endif
