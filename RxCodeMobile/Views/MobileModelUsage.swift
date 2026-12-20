import RxCodeCore
import RxCodeSync
import SwiftUI

/// Account windows are shared across models. Antigravity reports its own model groups.
struct MobileModelUsage: View {
    @EnvironmentObject private var state: MobileAppState

    private var antigravity: UsagePluginSnapshot? {
        state.usageDashboard.snapshots
            .filter { $0.pluginID == ACPUsageProvider.antigravity.pluginID }
            .max { $0.fetchedAt < $1.fetchedAt }
    }

    var body: some View {
        Section {
            provider("Claude Code", icon: "sun.max.fill", color: ClaudeTheme.accent,
                     metrics: windows(state.desktopUsage?.claudeCode))
            provider("Codex", icon: "chevron.left.forwardslash.chevron.right", color: .blue,
                     metrics: windows(state.desktopUsage?.codex))
            provider("Antigravity", icon: "mountain.2.fill", color: .indigo,
                     metrics: antigravity?.metrics ?? [], stale: antigravity?.isStale() == true)
        } header: {
            Text("Usage")
        } footer: {
            Text("Claude Code and Codex share limits across models in each account. Antigravity reports limits by model group.")
        }
    }

    private func windows(_ limits: RateLimitUsage?) -> [UsageMetric] {
        guard let limits else { return [] }
        var result: [UsageMetric] = []
        if limits.hasFiveHourLimit {
            result.append(.init("5h", String(localized: "5 hours"), value: limits.fiveHourPercent,
                                unit: "%", resetsAt: limits.fiveHourResetsAt))
        }
        if let daily = limits.twentyFourHourPercent {
            result.append(.init("24h", String(localized: "24 hours"), value: daily,
                                unit: "%", resetsAt: limits.twentyFourHourResetsAt))
        }
        result.append(.init("7d", String(localized: "Weekly"), value: limits.sevenDayPercent,
                            unit: "%", resetsAt: limits.sevenDayResetsAt))
        return result
    }

    private func provider(_ title: LocalizedStringKey, icon: String, color: Color,
                          metrics: [UsageMetric], stale: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: icon).foregroundStyle(color).frame(width: 22)
                Text(title).font(.headline)
                Spacer()
                if stale && !metrics.isEmpty {
                    Text("Last known").font(.caption).foregroundStyle(.secondary)
                }
            }
            if metrics.isEmpty {
                Text("No usage reported by your Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(metrics) { metric in
                VStack(spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(metric.title).font(.subheadline)
                        if let date = metric.resetsAt {
                            Text("Resets \(date.formatted(.relative(presentation: .named)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if metric.unit == "%", let value = metric.value {
                            Text("\(RateLimitUsage.formattedPercent(value)) used")
                                .font(.footnote.weight(.medium)).monospacedDigit()
                        } else {
                            Text(metric.formattedValue).font(.footnote)
                        }
                    }
                    if metric.unit == "%", let value = metric.value {
                        ProgressView(value: min(100, max(0, value)), total: 100)
                            .tint(value >= 90 ? .red : color)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 6)
    }
}
