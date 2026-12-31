import RxCodeCore
import SwiftUI

/// How much the leading part of the status line shows. The footer picks the
/// first one that fits, so segments are simplified instead of truncated.
enum StatusLineDensity {
    /// Labels, bars, percentages and reset countdowns.
    case full
    /// Bars and percentages only.
    case condensed
    /// Every limit collapsed into one bar chart that opens a popover.
    case chart
    /// The bar chart, with the provider reduced to its icon.
    case minimal

    var showsProviderName: Bool { self != .minimal }
}

/// Totals the response time in its own body, so a streamed chunk re-evaluates only
/// this view and the footer updates when the total changes.
struct ResponseDurationReader: View {
    @Environment(ChatBridge.self) private var chatBridge
    @Binding var total: Double

    static func total(of messages: [ChatMessage]) -> Double {
        messages.reduce(0) { $1.role == .assistant ? $0 + ($1.duration ?? 0) : $0 }
    }

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: Self.total(of: chatBridge.messages), initial: true) { _, new in
                total = new
            }
    }
}

/// Fills the offered width and centers the footer vertically, without measuring it.
///
/// Each update makes the window ask for its minimum size, and enclosing stacks ask
/// for alignment guides at that width. Passing those questions on makes
/// `ViewThatFits` rebuild its candidates and their menus for the narrowest layout,
/// then again for the visible one. That kept the main thread busy during a reply.
struct StatusLineLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(bounds.size))
        }
    }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}

/// One limit the footer tracks: a rate-limit window or the context window.
struct StatusUsageMeter: Identifiable {
    let id: String
    let icon: String
    let title: Text
    /// Short name read out with the percentage, such as "5h".
    let shortLabel: String
    let percent: Double?
    var resetsAt: Date?

    var summary: String {
        "\(shortLabel) \(percent.map(RateLimitUsage.formattedPercent) ?? "--")"
    }

    static func color(for percent: Double) -> Color {
        if percent >= 90 { return ClaudeTheme.statusError }
        if percent >= 70 { return ClaudeTheme.statusWarning }
        return ClaudeTheme.statusSuccess
    }
}

/// Bar chart small enough for the footer, with one vertical bar per limit.
struct StatusUsageMiniChart: View {
    let meters: [StatusUsageMeter]

    static let barHeight: CGFloat = 14

    /// Any measured usage stays visible, however small.
    static func fillHeight(for percent: Double?) -> CGFloat {
        guard let percent, percent > 0 else { return 0 }
        return max(2, barHeight * min(percent, 100) / 100)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(meters) { meter in
                RoundedRectangle(cornerRadius: 1)
                    .fill(ClaudeTheme.textTertiary.opacity(0.3))
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(StatusUsageMeter.color(for: meter.percent ?? 0))
                            .frame(height: Self.fillHeight(for: meter.percent))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 1))
                    .frame(width: 5, height: Self.barHeight)
            }
        }
    }
}

/// Everything the collapsed bar chart stands for, one meter per limit.
struct StatusUsagePopover<Footer: View>: View {
    let meters: [StatusUsageMeter]
    let countdown: (Date) -> String
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Usage", bundle: .module)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)
            ForEach(meters) { meter in
                row(meter)
            }
            footer
        }
        .font(.system(size: ClaudeTheme.size(12)))
        .foregroundStyle(ClaudeTheme.textSecondary)
        .padding(14)
        .frame(width: 260, alignment: .leading)
    }

    private func row(_ meter: StatusUsageMeter) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: meter.icon)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                meter.title
                Spacer(minLength: 8)
                Text(verbatim: meter.percent.map(RateLimitUsage.formattedPercent) ?? "--")
                    .monospacedDigit()
                    .foregroundStyle(meter.percent.map(StatusUsageMeter.color) ?? ClaudeTheme.textTertiary)
            }
            ProgressView(value: min(max(meter.percent ?? 0, 0), 100), total: 100)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .tint(StatusUsageMeter.color(for: meter.percent ?? 0))
                .accessibilityHidden(true)
            if let resetsAt = meter.resetsAt, resetsAt.timeIntervalSinceNow > 0 {
                Text("Resets in \(countdown(resetsAt))", bundle: .module)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// A labelled value, aligned to both edges of a footer popover.
struct StatusPopoverRow: View {
    let icon: String
    let title: Text
    let value: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .frame(width: 14)
                .accessibilityHidden(true)
            title
            Spacer(minLength: 8)
            Text(verbatim: value)
                .monospacedDigit()
                .foregroundStyle(ClaudeTheme.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Response time and runtime version, for footers too narrow to list them.
struct StatusSessionPopover: View {
    let duration: String
    let version: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Session", bundle: .module)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)
            StatusPopoverRow(icon: "stopwatch", title: Text("Response time", bundle: .module), value: duration)
            if let version {
                StatusPopoverRow(icon: "sparkle", title: Text("Version", bundle: .module), value: version)
            }
        }
        .font(.system(size: ClaudeTheme.size(12)))
        .foregroundStyle(ClaudeTheme.textSecondary)
        .padding(14)
        .frame(width: 240, alignment: .leading)
    }
}
