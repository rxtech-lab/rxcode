import Charts
import RxCodeCore
import SwiftUI

@MainActor @Observable
final class ContainerMonitor {
    struct Point: Identifiable {
        let id: Date
        let cpu: Double
        let memory: Int64
    }

    private struct Snapshot {
        let date: Date
        let samples: [String: ContainerSample]
        let total: Point
    }

    private(set) var latest: [String: ContainerSample] = [:]
    private var history: [Snapshot] = []
    private(set) var issue: String?

    func points(for id: String?) -> [Point] {
        history.compactMap { snapshot in
            guard let id else { return snapshot.total }
            guard let sample = snapshot.samples[id] else { return nil }
            return Point(id: snapshot.date, cpu: sample.cpuUtilization, memory: sample.memoryUsageBytes)
        }
    }

    func record(_ samples: [ContainerSample], at date: Date = .now) {
        latest = Dictionary(samples.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        issue = nil
        guard !latest.isEmpty else { return }
        let total = Point(id: date, cpu: latest.values.reduce(0) { $0 + $1.cpuUtilization },
                          memory: latest.values.reduce(0) { $0 + $1.memoryUsageBytes })
        history.append(Snapshot(date: date, samples: latest, total: total))
        if history.count > 60 { history.removeFirst() }
    }

    func watch(_ lifecycle: any ContainerLifecycle) async {
        history = []
        latest = [:]
        issue = nil
        while !Task.isCancelled {
            do {
                let samples = try await lifecycle.samples()
                try Task.checkCancellation()
                record(samples)
                if latest.isEmpty { issue = "No samples available. Refresh to check the container state." }
            } catch {
                guard !Task.isCancelled else { return }
                latest = [:]
                issue = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}

struct ContainerDetail: View {
    @Environment(ContainersModel.self) private var model
    let id: String
    @Bindable var inspection: ContainerInspection

    var body: some View {
        Group {
            if let item = model.inventory.containers.first(where: { $0.id == id }) {
                let panels = model.isRemote ? ContainerPanel.allCases.filter { $0 != .exec } : ContainerPanel.allCases
                VStack(spacing: 0) {
                    ContainerHeading(icon: "cube", title: id, subtitle: item.imageDisplayName) {
                        ContainerBadge(text: item.state.capitalized, color: item.running ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
                        if model.canMutate {
                            Group {
                                if item.running {
                                    Button("Restart…", systemImage: "arrow.clockwise") { model.sheet = .action(.restart(item)) }
                                        .help("Restart Container…")
                                    Button("Stop…", systemImage: "stop.fill") { model.sheet = .action(.stop(item)) }
                                        .help("Stop Container…")
                                } else if item.isStopped {
                                    Button("Start…", systemImage: "play.fill") { model.sheet = .action(.start(item)) }
                                        .buttonStyle(.borderedProminent).help("Start Container…")
                                    Button("Delete…", systemImage: "trash", role: .destructive) { model.sheet = .action(.delete(item)) }
                                        .help("Delete Container…")
                                }
                            }.labelStyle(.iconOnly)
                        }
                    }
                    Picker("Container", selection: $inspection.panel) {
                        ForEach(panels) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 410).padding([.horizontal, .bottom], 16)
                    ClaudeThemeDivider()
                    Group {
                        switch inspection.panel {
                        case .overview: ContainerOverview(item: item)
                        case .logs: ContainerLogs(item: item, inspection: inspection)
                        case .resources where item.running: ContainerResources(item: item)
                        case .exec where item.running && !model.isRemote: ContainerExec(id: item.id, connection: inspection.shell)
                        default:
                            ContentUnavailableView("Container Stopped", systemImage: "stop.circle",
                                description: Text("Start this container to use \(inspection.panel.rawValue)."))
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView("Container Unavailable", systemImage: "cube")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ContainerResources: View {
    @Environment(ContainersModel.self) private var model
    let item: ManagedContainerInfo
    private var monitor: ContainerMonitor { model.monitor }

    var body: some View {
        Group {
            if let sample = monitor.latest[item.statsKey] {
                ScrollView {
                    VStack(spacing: 16) {
                        ContainerUsageCharts(containerID: item.statsKey)
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                            row("cpu", "CPUs", item.cpus.map(String.init) ?? "—")
                            row("memorychip", "Memory limit", containerBytes(sample.memoryLimitBytes))
                            row("list.bullet.rectangle", "Processes", String(sample.numProcesses))
                            ClaudeThemeDivider()
                            row("network", "Received / sent", pair(sample.networkRxBytes, sample.networkTxBytes))
                            row("internaldrive", "Read / written", pair(sample.blockReadBytes, sample.blockWriteBytes))
                        }.padding(18).claudeCard()
                        Label("Live · Last \(monitor.points(for: item.statsKey).count) samples", systemImage: "waveform.path.ecg")
                            .font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                    }.padding(20)
                }
            } else if let issue = monitor.issue ?? (monitor.latest.isEmpty ? nil : "No sample for this container.") {
                ContentUnavailableView("Metrics Unavailable", systemImage: "chart.xyaxis.line", description: Text(issue))
            } else { ProgressView("Sampling resources…") }
        }
    }

    private func pair(_ first: Int64, _ second: Int64) -> String {
        "\(containerBytes(first)) / \(containerBytes(second))"
    }

    private func row(_ icon: String, _ label: String, _ value: String) -> some View {
        GridRow {
            Label(label, systemImage: icon).foregroundStyle(ClaudeTheme.textSecondary)
            Spacer()
            Text(value).monospacedDigit().gridColumnAlignment(.trailing)
        }
    }
}

struct ContainerUsageCharts: View {
    @Environment(ContainersModel.self) private var model
    var containerID: String?

    var body: some View {
        let monitor = model.monitor
        let points = monitor.points(for: containerID)
        let current = containerID.flatMap { monitor.latest[$0] }
        if let issue = monitor.issue {
            Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(ClaudeTheme.statusWarning)
        } else if monitor.latest.isEmpty {
            ProgressView("Sampling resources…").controlSize(.small)
        } else if let value = points.last, containerID == nil || current != nil {
            let limit = current?.memoryLimitBytes
            let cpu = graph("CPU", value.cpu.formatted(.percent.precision(.fractionLength(1))),
                            color: ClaudeTheme.accent, scale: "100% per core", points: points) { $0.cpu }
            let memory = graph("Memory", containerBytes(value.memory), color: ClaudeTheme.statusRunning,
                               scale: limit.map { "of " + containerBytes($0) } ?? "Total usage", points: points) { Double($0.memory) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { cpu; memory }.frame(minWidth: 504)
                VStack(spacing: 14) { cpu; memory }
            }
        } else {
            Label("No sample for this container.", systemImage: "chart.xyaxis.line")
                .foregroundStyle(ClaudeTheme.textSecondary)
        }
    }

    private func graph(_ title: String, _ value: String, color: Color, scale: String,
                       points: [ContainerMonitor.Point], sample: @escaping (ContainerMonitor.Point) -> Double) -> some View {
        let upperBound = max(points.map { sample($0) }.max() ?? 0, title == "CPU" ? 0.01 : 1_048_576)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: title == "CPU" ? "cpu" : "memorychip").foregroundStyle(color)
                Spacer()
                Text(scale).font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
            }
            Text(value).font(.title2.bold()).monospacedDigit()
            Chart(points) { point in
                let x = PlottableValue.value("Time", point.id)
                let y = PlottableValue.value(title, sample(point))
                AreaMark(x: x, y: y)
                    .foregroundStyle(.linearGradient(colors: [color.opacity(0.28), color.opacity(0.02)],
                                                     startPoint: .top, endPoint: .bottom))
                LineMark(x: x, y: y).foregroundStyle(color)
                if point.id == points.last?.id {
                    PointMark(x: x, y: y).foregroundStyle(color).symbolSize(20)
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { mark in
                    AxisGridLine().foregroundStyle(ClaudeTheme.divider)
                    if let tick = mark.as(Double.self) {
                        AxisValueLabel {
                            Text(title == "CPU" ? tick.formatted(.percent.precision(.fractionLength(0...1))) :
                                tick == 0 ? "0" : containerBytes(Int64(tick)))
                                .font(.caption2.monospacedDigit()).foregroundStyle(ClaudeTheme.textSecondary)
                        }
                    }
                }
            }
            .chartYScale(domain: 0...(upperBound * 1.1))
            .frame(height: 68)
            HStack {
                if let first = points.first, points.count > 1 {
                    Text(first.id, format: .dateTime.hour().minute().second())
                }
                Spacer()
                if let last = points.last {
                    Text(last.id, format: .dateTime.hour().minute().second())
                }
            }.font(.caption.monospacedDigit()).foregroundStyle(ClaudeTheme.textTertiary)
        }
        .padding(14)
        .claudeCard()
    }
}
