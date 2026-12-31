import SwiftUI
import RxCodeCore

struct StatusLineView: View {
    var accessory: AnyView? = nil
    @Environment(ChatBridge.self) private var chatBridge
    @State private var localResources: (memory: UInt64?, gpu: UInt64?, context: Int?)?
    @State private var localFooter: (modelID: String, cached: Int, preparing: Bool, canRelease: Bool)?
    @State private var showReleaseConfirmation = false
    @State private var releaseModelID: String?
    @State private var isReleasing = false
    @State private var releaseStatus: String?
    @State private var showFiveHourPopover = false
    @State private var showSevenDayPopover = false
    @State private var showContextPopover = false
    @State private var showAdvicePopover = false
    @State private var showUsagePopover = false
    @State private var showSessionPopover = false
    @State private var showACPUsage = false
    @State private var isRefreshingACPUsage = false

    /// Published by `ResponseDurationReader`. Reading `messages` here would rebuild
    /// the whole footer for every streamed chunk.
    @State private var totalResponseDuration: Double = 0

    private var contextPercentage: Double? {
        guard let pct = chatBridge.lastTurnContextUsedPercentage else { return nil }
        return min(pct, 100)
    }

    var body: some View {
        StatusLineLayout { segments }
        .frame(height: 28)
        .padding(.bottom, 4)
        .background(ClaudeTheme.surfacePrimary)
        .background { ResponseDurationReader(total: $totalResponseDuration) }
        .overlay(alignment: .top) {
            ClaudeTheme.divider.frame(height: 0.5)
        }
        .task(id: "\(chatBridge.agentProvider.rawValue):\(chatBridge.modelDisplayName)") {
            localResources = nil
            localFooter = nil
            guard chatBridge.agentProvider == .localAgent else { return }
            while !Task.isCancelled {
                let resources = await chatBridge.fetchLocalResourcesHandler?()
                let footer = await chatBridge.fetchLocalModelFooterHandler?()
                guard !Task.isCancelled else { return }
                localResources = resources
                localFooter = footer
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        .confirmationDialog("Release model from memory?", isPresented: $showReleaseConfirmation) {
            Button("Release model") {
                guard let releaseModelID, !isReleasing else { return }
                isReleasing = true
                releaseStatus = "Releasing model…"
                Task {
                    let released = await chatBridge.releaseLocalModelHandler?(releaseModelID) ?? false
                    isReleasing = false
                    releaseStatus = released ? "Model released" : "Model is busy or already released"
                    try? await Task.sleep(for: .seconds(3))
                    releaseStatus = nil
                }
            }
            Button("Cancel", role: .cancel) { releaseModelID = nil }
        } message: {
            Text("The model will load again when you send the next message.")
        }
        .overlay(alignment: .bottom) {
            if let releaseStatus {
                Text(releaseStatus)
                    .padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .offset(y: -36)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .task(id: "\(chatBridge.agentProvider.rawValue):\(chatBridge.selectedModelID)") {
            guard chatBridge.agentProvider.staticCapabilities.contains(.getUsage) else { return }
            if chatBridge.agentProvider == .acp {
                await chatBridge.refreshACPUsage(force: false)
                return
            }
            if await chatBridge.fetchRateLimit() == nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                _ = await chatBridge.fetchRateLimit()
            }
        }
        .onChange(of: chatBridge.isStreaming) { old, new in
            if old && !new && chatBridge.agentProvider.staticCapabilities.contains(.getUsage) {
                Task {
                    if chatBridge.agentProvider == .acp {
                        await chatBridge.refreshACPUsage(force: true)
                    } else {
                        _ = await chatBridge.fetchRateLimit()
                    }
                }
            }
        }
        .onChange(of: chatBridge.acpUsageSnapshot?.id) {
            showACPUsage = false
        }
        .sheet(isPresented: $showACPUsage) {
            NavigationStack {
                ScrollView {
                    if let snapshot = chatBridge.acpUsageSnapshot {
                        UsagePluginDetailView(snapshot: snapshot, configuration: .init(integrationID: snapshot.id))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if isRefreshingACPUsage {
                        ProgressView("Refreshing usage…")
                            .padding()
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .navigationTitle(isGoogleAntigravity ? "Google usage limits" : "ACP usage limits")
                .toolbar {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            guard !isRefreshingACPUsage else { return }
                            isRefreshingACPUsage = true
                            Task {
                                await chatBridge.refreshACPUsage(force: true)
                                isRefreshingACPUsage = false
                            }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .disabled(isRefreshingACPUsage)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showACPUsage = false }
                    }
                }
            }
            .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 520, maxHeight: .infinity)
        }
    }


    private var segments: some View {
        HStack(spacing: 10) {
            // Outranks the other segments, so the footer gives up the version, the
            // duration and the accessory's text before it simplifies usage.
            ViewThatFits(in: .horizontal) {
                leadingSegments(.full)
                leadingSegments(.condensed)
                leadingSegments(.chart)
                leadingSegments(.minimal)
            }
            .layoutPriority(2)

            // Kept outside ViewThatFits: it loads its own data, and a second copy
            // changing width could make the footer flip between layouts.
            accessory
                .layoutPriority(1)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    durationSegment()
                    if currentRuntimeVersion != nil {
                        ClaudeThemeDivider().frame(height: 12)
                        versionSegment()
                    }
                }
                sessionInfoSegment { durationSegment() }
                sessionInfoSegment {
                    Image(systemName: "info.circle")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .lineLimit(1)
        .font(.system(size: ClaudeTheme.size(12), weight: .medium, design: .monospaced))
        .padding(.leading, 12)
        .padding(.trailing, 20)
    }

    // MARK: - Leading Segments

    private func leadingSegments(_ density: StatusLineDensity) -> some View {
        HStack(spacing: 10) {
            providerMenuSegment(showsName: density.showsProviderName)

            if chatBridge.agentProvider != .flowcy {
                switch density {
                case .full, .condensed:
                    let condensed = density == .condensed
                    ClaudeThemeDivider().frame(height: 12)
                    usageSegments(condensed: condensed)
                    rateLimitAdviceSegment()

                    if !chatBridge.studioKind.isStudio {
                        ClaudeThemeDivider().frame(height: 12)
                        contextSegment(condensed: condensed)
                    }
                case .chart, .minimal:
                    if hasUsageDetails {
                        ClaudeThemeDivider().frame(height: 12)
                        usageChartSegment()
                    }
                    rateLimitAdviceSegment()
                }
            }
        }
    }

    // MARK: - Usage Chart

    private var hasUsageDetails: Bool {
        !usageMeters.isEmpty || chatBridge.agentProvider == .localAgent || chatBridge.acpUsageSnapshot != nil
    }

    /// The limits shown by the full footer, in the same order.
    private var usageMeters: [StatusUsageMeter] {
        var meters: [StatusUsageMeter] = []
        let rateLimit = chatBridge.rateLimitUsage
        switch chatBridge.agentProvider {
        case .claudeCode:
            meters = [fiveHourMeter(rateLimit?.fiveHourPercent, resetsAt: rateLimit?.fiveHourResetsAt),
                      sevenDayMeter(rateLimit?.sevenDayPercent, resetsAt: rateLimit?.sevenDayResetsAt)]
        case .codex:
            if rateLimit?.hasFiveHourLimit ?? true {
                meters.append(fiveHourMeter(rateLimit?.fiveHourPercent, resetsAt: rateLimit?.fiveHourResetsAt))
            }
            meters.append(sevenDayMeter(rateLimit?.sevenDayPercent, resetsAt: rateLimit?.sevenDayResetsAt))
        case .acp:
            if let snapshot = chatBridge.acpUsageSnapshot {
                if let windows = snapshot.acpQuotaWindows() {
                    if let metric = windows.fiveHour {
                        meters.append(fiveHourMeter(metric.value ?? 0, resetsAt: metric.resetsAt))
                    }
                    if let metric = windows.weekly {
                        meters.append(sevenDayMeter(metric.value ?? 0, resetsAt: metric.resetsAt))
                    }
                } else if let metric = highestPercentMetric(in: snapshot) {
                    meters.append(StatusUsageMeter(id: "acp", icon: "chart.bar", title: Text(verbatim: metric.title),
                                                   shortLabel: metric.title, percent: metric.value, resetsAt: metric.resetsAt))
                }
            } else if chatBridge.supportsACPUsage {
                meters = [fiveHourMeter(nil, resetsAt: nil), sevenDayMeter(nil, resetsAt: nil)]
            }
        case .localAgent, .flowcy, .remote:
            break
        }
        if !chatBridge.studioKind.isStudio {
            meters.append(StatusUsageMeter(id: "context", icon: "memorychip", title: Text("Context window", bundle: .module),
                                           shortLabel: String(localized: "context", bundle: .module),
                                           percent: contextPercentage?.rounded(.towardZero)))
        }
        return meters
    }

    private func fiveHourMeter(_ percent: Double?, resetsAt: Date?) -> StatusUsageMeter {
        StatusUsageMeter(id: "5h", icon: "clock", title: Text("5-hour rate limit", bundle: .module),
                         shortLabel: String(localized: "5h", bundle: .module), percent: percent, resetsAt: resetsAt)
    }

    private func sevenDayMeter(_ percent: Double?, resetsAt: Date?) -> StatusUsageMeter {
        StatusUsageMeter(id: "7d", icon: "calendar", title: Text("7-day rate limit", bundle: .module),
                         shortLabel: String(localized: "7d", bundle: .module), percent: percent, resetsAt: resetsAt)
    }

    private func highestPercentMetric(in snapshot: UsagePluginSnapshot) -> UsageMetric? {
        snapshot.metrics.filter { $0.unit == "%" && $0.value?.isFinite == true }
            .max { ($0.value ?? 0) < ($1.value ?? 0) }
    }

    private func usageChartSegment() -> some View {
        let meters = usageMeters
        let summary = meters.map(\.summary).joined(separator: " · ")
        return Button { showUsagePopover.toggle() } label: {
            Group {
                if meters.isEmpty {
                    Image(systemName: "chart.bar")
                        .font(.system(size: ClaudeTheme.size(10)))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                } else {
                    StatusUsageMiniChart(meters: meters)
                }
            }
            .padding(.horizontal, 4)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(summary)
        .accessibilityLabel(Text("Usage", bundle: .module))
        .accessibilityValue(Text(verbatim: summary))
        .accessibilityIdentifier("status-usage-chart")
        .popover(isPresented: $showUsagePopover, arrowEdge: .top) {
            StatusUsagePopover(meters: usageMeters, countdown: shortCountdown(until:)) {
                usagePopoverFooter()
            }
        }
    }

    @ViewBuilder
    private func usagePopoverFooter() -> some View {
        if chatBridge.agentProvider == .localAgent {
            StatusPopoverRow(icon: "memorychip", title: Text("Model RAM", bundle: .module),
                             value: resourceBytes(localResources?.memory))
            if showsLocalModelControls {
                StatusPopoverRow(icon: "arrow.trianglehead.2.clockwise", title: Text("Cached tokens", bundle: .module),
                                 value: localFooter?.cached.formatted() ?? "—")
                Button {
                    showUsagePopover = false
                    requestModelRelease()
                } label: {
                    Text("Release model from memory", bundle: .module)
                }
                .disabled(!canReleaseModel)
            }
        } else if let snapshot = chatBridge.acpUsageSnapshot, chatBridge.agentProvider == .acp {
            if let error = snapshot.error {
                Text(verbatim: error)
                    .foregroundStyle(ClaudeTheme.statusWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                showUsagePopover = false
                showACPUsage = true
            } label: {
                Text("View all limits", bundle: .module)
            }
        }
    }

    // MARK: - Session Segments

    private func durationSegment() -> some View {
        HStack(spacing: 4) {
            Image(systemName: "stopwatch")
                .font(.system(size: ClaudeTheme.size(10)))
            Text(formatTotalDuration(totalResponseDuration))
        }
        .foregroundStyle(ClaudeTheme.textTertiary)
    }

    /// Opens the duration and version when they don't both fit.
    private func sessionInfoSegment(@ViewBuilder label: () -> some View) -> some View {
        Button { showSessionPopover.toggle() } label: {
            label()
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text("Session", bundle: .module))
        .accessibilityLabel(Text("Session", bundle: .module))
        .accessibilityValue(formatTotalDuration(totalResponseDuration))
        .popover(isPresented: $showSessionPopover, arrowEdge: .top) {
            StatusSessionPopover(duration: formatTotalDuration(totalResponseDuration),
                                 version: currentRuntimeVersion.map { "\(currentRuntimeShortName) \($0)" })
        }
    }

    @ViewBuilder
    private func versionSegment() -> some View {
        if let cli = currentRuntimeVersion {
            HStack(spacing: 4) {
                Image(systemName: "sparkle")
                    .font(.system(size: ClaudeTheme.size(10)))
                Text("\(currentRuntimeShortName) \(cli)")
            }
            .foregroundStyle(ClaudeTheme.textTertiary)
        }
    }

    private var currentRuntimeVersion: String? {
        switch chatBridge.agentProvider {
        case .claudeCode: return chatBridge.claudeVersion
        case .codex: return chatBridge.codexVersion
        case .acp, .localAgent, .flowcy, .remote: return nil
        }
    }

    private var isGoogleAntigravity: Bool {
        chatBridge.agentProvider == .acp && chatBridge.isGoogleAntigravity
    }

    private var currentProviderDisplayName: String {
        isGoogleAntigravity ? "Google" : chatBridge.agentProvider.displayNameText
    }

    private var currentRuntimeShortName: String {
        switch chatBridge.agentProvider {
        case .claudeCode: return "CC"
        case .codex: return "Codex"
        case .acp: return isGoogleAntigravity ? "Google" : "ACP"
        case .localAgent: return "Local"
        case .flowcy: return "Flowcy"
        case .remote: return "Remote"
        }
    }

    // MARK: - Provider Menu

    private func providerMenuSegment(showsName: Bool) -> some View {
        Menu {
            // A runtime is chosen with its model, in the model picker.
            ForEach(AgentProvider.allCases.filter { $0 != .remote }, id: \.self) { provider in
                if provider == .acp && (chatBridge.hasGoogleAntigravity || isGoogleAntigravity) {
                    Button {
                        chatBridge.selectGoogleAntigravity()
                    } label: {
                        Text("Google")
                        if isGoogleAntigravity {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Button {
                    chatBridge.setSessionProvider(provider)
                } label: {
                    Text(provider.displayName)
                    if chatBridge.agentProvider == provider && !(provider == .acp && isGoogleAntigravity) {
                        Image(systemName: "checkmark")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: chatBridge.agentProvider == .codex ? "chevron.left.forwardslash.chevron.right" : "cpu")
                    .font(.system(size: ClaudeTheme.size(10)))
                if showsName { Text(currentProviderDisplayName) }
                Image(systemName: "chevron.down")
                    .font(.system(size: ClaudeTheme.size(8), weight: .semibold))
                    .foregroundStyle(ClaudeTheme.textTertiary)
            }
            .foregroundStyle(ClaudeTheme.statusSuccess)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Client: \(currentProviderDisplayName)")
        .accessibilityLabel(Text(verbatim: currentProviderDisplayName))
    }

    // MARK: - Usage Segments

    @ViewBuilder
    private func usageSegments(condensed: Bool) -> some View {
        let rateLimit = chatBridge.rateLimitUsage
        switch chatBridge.agentProvider {
        case .claudeCode:
            rateLimitSegment(
                label: String(localized: "5h", bundle: .module),
                icon: "clock",
                condensed: condensed,
                percent: rateLimit?.fiveHourPercent,
                resetsAt: rateLimit?.fiveHourResetsAt,
                isPresented: $showFiveHourPopover,
                title: "5-hour rate limit",
                body: "Tracks usage against Anthropic's rolling 5-hour limit. Resets gradually as older requests age out."
            )
            rateLimitSegment(
                label: String(localized: "7d", bundle: .module),
                icon: "calendar",
                condensed: condensed,
                percent: rateLimit?.sevenDayPercent,
                resetsAt: rateLimit?.sevenDayResetsAt,
                isPresented: $showSevenDayPopover,
                title: "7-day rate limit",
                body: "Tracks usage against Anthropic's rolling 7-day limit. Resets gradually as older requests age out."
            )
        case .codex:
            // Plans without a separate 5-hour limit report it as a copy of the
            // 7-day window; only show the real one.
            if rateLimit?.hasFiveHourLimit ?? true {
                rateLimitSegment(
                    label: String(localized: "5h", bundle: .module),
                    icon: "clock",
                    condensed: condensed,
                    percent: rateLimit?.fiveHourPercent,
                    resetsAt: rateLimit?.fiveHourResetsAt,
                    isPresented: $showFiveHourPopover,
                    title: "5-hour rate limit",
                    body: "Tracks usage against Codex's rolling 5-hour limit. Resets gradually as older requests age out."
                )
            }
            rateLimitSegment(
                label: String(localized: "7d", bundle: .module),
                icon: "calendar",
                condensed: condensed,
                percent: rateLimit?.sevenDayPercent,
                resetsAt: rateLimit?.sevenDayResetsAt,
                isPresented: $showSevenDayPopover,
                title: "7-day rate limit",
                body: "Tracks usage against Codex's rolling 7-day limit. Resets gradually as older requests age out."
            )
        case .localAgent:
            Label {
                if condensed {
                    Text(verbatim: resourceBytes(localResources?.memory))
                } else {
                    Text("Model RAM \(resourceBytes(localResources?.memory))")
                }
            } icon: {
                Image(systemName: "memorychip")
            }
                .help("Memory of the local model process, including model weights, cache, and runtime overhead. Excludes other apps and system memory.")
            if showsLocalModelControls {
                if !condensed {
                    Label("Cached \(localFooter?.cached.formatted() ?? "—") tokens", systemImage: "arrow.trianglehead.2.clockwise")
                        .help("Prompt tokens reused from cache by the latest model request. Resets when the model is released.")
                }
                if localFooter?.preparing == true {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        if !condensed { Text("Loading model…") }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Loading model…")
                }
                Button {
                    requestModelRelease()
                } label: {
                    Image(systemName: "eject")
                }
                .buttonStyle(.plain)
                .disabled(!canReleaseModel)
                .help("Release model from memory")
                .accessibilityLabel("Release model from memory")
            }
        case .acp:
            acpUsageSegments(condensed: condensed)
        case .flowcy, .remote:
            EmptyView()
        }
    }

    private var showsLocalModelControls: Bool {
        !chatBridge.studioKind.isStudio || chatBridge.studioKind == .decision
    }

    private var canReleaseModel: Bool {
        localFooter?.canRelease == true && !chatBridge.isStreaming && !isReleasing
    }

    private func requestModelRelease() {
        releaseModelID = localFooter?.modelID
        showReleaseConfirmation = true
    }

    @ViewBuilder
    private func acpUsageSegments(condensed: Bool) -> some View {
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

    // MARK: - Rate Limit Advice

    /// Warning shown when the selected model is close to (or burning through)
    /// its usage limits, with cheaper models and providers to switch to.
    @ViewBuilder
    private func rateLimitAdviceSegment() -> some View {
        if let advice = chatBridge.rateLimitAdvice {
            Image(systemName: advice.severity == .warning ? "exclamationmark.triangle.fill" : "lightbulb")
                .font(.system(size: ClaudeTheme.size(10)))
                .foregroundStyle(advice.severity == .warning ? ClaudeTheme.statusWarning : ClaudeTheme.textTertiary)
                .contentShape(Rectangle())
                .help(advice.tooltip)
                .onTapGesture { showAdvicePopover.toggle() }
                .popover(isPresented: $showAdvicePopover, arrowEdge: .top) {
                    RateLimitAdvicePopover(advice: advice) { providerRaw in
                        showAdvicePopover = false
                        if let provider = AgentProvider(rawValue: providerRaw) {
                            chatBridge.setSessionProvider(provider)
                        }
                    }
                }
                .accessibilityLabel(Text(advice.headline))
        }
    }

    // MARK: - Rate Limit Segment

    @ViewBuilder
    private func rateLimitSegment(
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

    // MARK: - Context Segment

    @ViewBuilder
    private func contextSegment(condensed: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "memorychip")
                .font(.system(size: ClaudeTheme.size(10)))
            if !condensed { Text("context", bundle: .module) }
            if !condensed, chatBridge.agentProvider == .localAgent, let capacity = localResources?.context {
                Text("\(capacity.formatted()) tokens", bundle: .module)
                    .help("Configured context limit for the local model. Usage percentage appears after the agent reports it.")
            }
            if let ctxPct = contextPercentage {
                miniBar(percent: ctxPct)
                Text("\(Int(ctxPct))%")
                    .foregroundStyle(colorForPercent(ctxPct))
            } else if condensed || chatBridge.agentProvider != .localAgent || localResources?.context == nil {
                Text("--")
            }
        }
        .foregroundStyle(ClaudeTheme.textTertiary)
        .contentShape(Rectangle())
        .onTapGesture { showContextPopover.toggle() }
        .popover(isPresented: $showContextPopover, arrowEdge: .top) {
            descriptionPopover(
                title: "Context window",
                body: "Portion of the current conversation's context window in use. When it fills, older messages may be summarized or dropped.",
                percent: contextPercentage?.rounded(.towardZero),
                resetsAt: nil
            )
        }
    }

    // MARK: - Description Popover

    @ViewBuilder
    private func descriptionPopover(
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

    private func miniBar(percent: Double, width: Int = 5) -> some View {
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

    private func colorForPercent(_ pct: Double) -> Color {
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

    private func shortCountdown(until date: Date) -> String {
        let remaining = date.timeIntervalSinceNow
        guard remaining > 0 else { return "" }
        return makeCountdownFormatter().string(from: remaining) ?? ""
    }

    private func formatTotalDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "—" }
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        f.allowedUnits = [.hour, .minute, .second]
        return f.string(from: seconds) ?? "—"
    }

    private func resourceBytes(_ bytes: UInt64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }
}
