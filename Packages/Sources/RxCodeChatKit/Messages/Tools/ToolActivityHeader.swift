import RxCodeCore
import SwiftUI

/// The same disclosure opens inline results on Mac and a timeline sheet on iPhone.
struct ToolActivityHeader: View {
    let tools: [ToolCall]
    let isStreaming: Bool
    let completionTitle: String?
    let isExpanded: Bool
    var showsBreakdown = false

    var body: some View {
        let counts = tools.reduce(into: [ToolActivityStatus: Int]()) { counts, tool in
            counts[ToolActivityStatus(tool: tool, isStreaming: isStreaming), default: 0] += 1
        }
        let status = [ToolActivityStatus.running, .failed, .interrupted]
            .first { counts[$0] != nil } ?? .succeeded
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneCard(status: status, counts: counts)
        } else {
            compactHeader(status: status, counts: counts)
        }
        #else
        compactHeader(status: status, counts: counts)
        #endif
    }

    @ViewBuilder
    private var title: some View {
        if let completionTitle {
            Text(verbatim: completionTitle)
        } else if let latest = tools.last {
            ToolActionLabel(latest)
        } else {
            Text("Tool calls")
        }
    }

    #if os(iOS)
    private func phoneCard(status: ToolActivityStatus, counts: [ToolActivityStatus: Int]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return HStack(spacing: 12) {
            ToolActivityBadge(status: status, systemImage: "wrench.and.screwdriver.fill", size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    title
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    ToolGroupFileChangesView(tools: tools)
                }
                Text(summary(counts))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .modifier(ToolGroupCountTransition(count: tools.count))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.bold))
                .foregroundStyle(ClaudeTheme.tertiaryLabel)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .background(ClaudeTheme.surfacePrimary, in: shape)
        .overlay { shape.strokeBorder(.separator.opacity(0.5), lineWidth: 0.5) }
        .contentShape(Rectangle())
    }
    #endif

    private func compactHeader(status: ToolActivityStatus, counts: [ToolActivityStatus: Int]) -> some View {
        HStack(spacing: 9) {
            ToolActivityIcon(symbol: symbol, status: status)
            FlowLayout(spacing: 9, lineSpacing: 4) {
                HStack(spacing: 6) {
                    title
                        .font(.system(size: ClaudeTheme.messageSize(14), weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                Text(summary(counts))
                    .font(.system(size: ClaudeTheme.messageSize(11), weight: .medium))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .modifier(ToolGroupCountTransition(count: tools.count))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(ClaudeTheme.textSecondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                if !showsBreakdown, let failed = counts[.failed] {
                    Text("\(failed) failed")
                        .font(.system(size: ClaudeTheme.messageSize(12), weight: .medium))
                        .foregroundStyle(ClaudeTheme.statusError)
                }
                ToolGroupFileChangesView(tools: tools)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .frame(minHeight: 44)
        #endif
        .contentShape(Rectangle())
    }

    private var symbol: String {
        guard completionTitle == nil, let latest = tools.last else { return "checkmark" }
        if latest.isACPExecution { return "terminal" }
        if ComputerUsePresentation.recognizes(latest.name) { return "desktopcomputer" }
        return ToolActivityPresentation.systemImage(for: latest.name)
    }

    private func summary(_ counts: [ToolActivityStatus: Int]) -> String {
        let count = tools.count == 1 ? "1 tool call" : "\(tools.count) tool calls"
        guard showsBreakdown else { return count }
        let states = ToolActivityStatus.allCases.compactMap { status in
            counts[status].map { "\($0) \(status.label.lowercased())" }
        }
        return ([count] + states).joined(separator: " · ")
    }
}

struct ToolActivityIcon: View {
    let symbol: String
    let status: ToolActivityStatus?
    var size: CGFloat = 28
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var statusSymbol: String {
        switch status {
        case .failed: "exclamationmark.triangle"
        case .interrupted: "pause.fill"
        case .running where reduceMotion: "hourglass"
        default: symbol
        }
    }

    var body: some View {
        let tint = status == .succeeded ? ClaudeTheme.textSecondary : status?.tint ?? ClaudeTheme.textSecondary
        Image(systemName: statusSymbol)
            .font(.system(size: size * 0.47, weight: .medium))
            .foregroundStyle(tint)
            .symbolEffect(.pulse, isActive: status == .running && !reduceMotion)
            .frame(width: size, height: size)
            .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: size * 0.32))
            .accessibilityLabel(status?.label ?? "")
            .accessibilityHidden(status == nil)
    }
}
