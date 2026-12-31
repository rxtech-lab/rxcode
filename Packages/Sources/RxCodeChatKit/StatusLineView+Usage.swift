import SwiftUI
import RxCodeCore

extension StatusLineView {
    func highestPercentMetric(in snapshot: UsagePluginSnapshot) -> UsageMetric? {
        snapshot.metrics.filter { $0.unit == "%" && $0.value?.isFinite == true }
            .max { ($0.value ?? 0) < ($1.value ?? 0) }
    }

    @ViewBuilder
    func acpUsageSegments(condensed: Bool) -> some View {
        if let snapshot = chatBridge.acpUsageSnapshot {
            if let windows = snapshot.acpQuotaWindows() {
                Button { showACPUsage = true } label: {
                    HStack(spacing: 10) {
                        if let fiveHour = windows.fiveHour {
                            acpWindowItem(label: String(localized: "5h", bundle: .module), icon: "clock", condensed: condensed, metric: fiveHour)
                        }
                        if let weekly = windows.weekly {
                            acpWindowItem(label: String(localized: "7d", bundle: .module), icon: "calendar", condensed: condensed, metric: weekly)
                        }
                        if snapshot.isStale() {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: ClaudeTheme.size(10)))
                                .foregroundStyle(ClaudeTheme.statusWarning)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(acpUsageTooltip(snapshot: snapshot, groupTitle: windows.groupTitle))
            } else {
                Button { showACPUsage = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chart.bar")
                        if snapshot.pluginID == ACPUsageProvider.antigravity.pluginID {
                            if snapshot.metrics.isEmpty {
                                Text("Usage unavailable")
                                    .foregroundStyle(ClaudeTheme.textTertiary)
                            } else {
                                Text("Usage limits")
                                    .foregroundStyle(ClaudeTheme.textSecondary)
                            }
                        } else if let metric = highestPercentMetric(in: snapshot) {
                            if !condensed { Text(metric.title) }
                            Text(metric.formattedValue)
                                .foregroundStyle(colorForPercent(metric.value ?? 0))
                        } else {
                            Text("Usage unavailable")
                                .foregroundStyle(ClaudeTheme.textTertiary)
                        }
                        if snapshot.isStale() {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: ClaudeTheme.size(10)))
                                .foregroundStyle(ClaudeTheme.statusWarning)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(snapshot.error ?? "\(snapshot.title): click to view all model limits and reset details.\(snapshot.isStale() ? " Data is stale or the last refresh failed." : "")")
            }
        } else if chatBridge.supportsACPUsage {
            HStack(spacing: 10) {
                acpPlaceholderItem(label: String(localized: "5h", bundle: .module), icon: "clock")
                acpPlaceholderItem(label: String(localized: "7d", bundle: .module), icon: "calendar")
            }
            .foregroundStyle(ClaudeTheme.textTertiary)
        }
    }

    private func acpWindowItem(label: String, icon: String, condensed: Bool, metric: UsageMetric) -> some View {
        let pct = metric.value ?? 0
        let countdown = metric.resetsAt.map(shortCountdown(until:)) ?? ""
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(10)))
            if !condensed {
                Text(label)
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
            miniBar(percent: pct)
            Text(RateLimitUsage.formattedPercent(pct))
                .foregroundStyle(colorForPercent(pct))
            if !condensed, !countdown.isEmpty {
                Text(countdown)
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
        }
    }

    private func acpPlaceholderItem(label: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(10)))
            Text(label)
            Text("--")
        }
    }

    private func acpUsageTooltip(snapshot: UsagePluginSnapshot, groupTitle: String?) -> String {
        let header = groupTitle.map { "\(snapshot.title) (\($0))" } ?? snapshot.title
        if let error = snapshot.error {
            return "\(header): \(error)"
        }
        return "\(header): click to view all model limits and reset details.\(snapshot.isStale() ? " Data is stale." : "")"
    }

    // MARK: - Rate Limit Segment

    @ViewBuilder
    func rateLimitSegment(
        label: String,
        icon: String,
        condensed: Bool,
        percent: Double?,
        resetsAt: Date?,
        isPresented: Binding<Bool>,
        title: LocalizedStringKey,
        body: LocalizedStringKey
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(10)))
            if !condensed {
                Text(label)
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
            if let pct = percent {
                miniBar(percent: pct)
                Text(RateLimitUsage.formattedPercent(pct))
                    .foregroundStyle(colorForPercent(pct))
                if !condensed, let resets = resetsAt {
                    Text(shortCountdown(until: resets))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
            } else {
                Text("--")
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { isPresented.wrappedValue.toggle() }
        .popover(isPresented: isPresented, arrowEdge: .top) {
            descriptionPopover(title: title, body: body, percent: percent, resetsAt: resetsAt)
        }
    }

    // MARK: - Description Popover

    @ViewBuilder
    func descriptionPopover(
        title: LocalizedStringKey,
        body: LocalizedStringKey,
        percent: Double?,
        resetsAt: Date?
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title, bundle: .module)
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)
            Text(body, bundle: .module)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let pct = percent {
                ClaudeThemeDivider()
                    .padding(.vertical, 2)
                HStack(spacing: 6) {
                    Text("Currently at \(RateLimitUsage.formattedPercent(pct))", bundle: .module)
                        .foregroundStyle(colorForPercent(pct))
                    if let resets = resetsAt, resets.timeIntervalSinceNow > 0 {
                        Text("·")
                            .foregroundStyle(ClaudeTheme.textTertiary)
                        Text("Resets in \(shortCountdown(until: resets))", bundle: .module)
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                }
                .font(.system(size: ClaudeTheme.size(11), weight: .medium))
            }
        }
        .padding(12)
        .frame(maxWidth: 280, alignment: .leading)
    }

    // MARK: - Mini Progress Bar

    func miniBar(percent: Double, width: Int = 5) -> some View {
        let filled = max(0, min(width, Int((percent / 100.0) * Double(width))))
        let empty = width - filled
        let color = colorForPercent(percent)

        return HStack(spacing: 1) {
            ForEach(0..<filled, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1)
                    .fill(color)
                    .frame(width: 4, height: 10)
            }
            ForEach(0..<empty, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1)
                    .fill(ClaudeTheme.borderSubtle)
                    .frame(width: 4, height: 10)
            }
        }
    }

    // MARK: - Helpers

    func colorForPercent(_ pct: Double) -> Color {
        StatusUsageMeter.color(for: pct)
    }

    private func makeCountdownFormatter() -> DateComponentsFormatter {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        f.allowedUnits = [.day, .hour, .minute]
        f.calendar = Calendar.current
        return f
    }

    func shortCountdown(until date: Date) -> String {
        let remaining = date.timeIntervalSinceNow
        guard remaining > 0 else { return "" }
        return makeCountdownFormatter().string(from: remaining) ?? ""
    }
}
