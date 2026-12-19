import Charts
import RxCodeCore
import SwiftUI

struct KubernetesMetrics: View {
    @Environment(KubernetesModel.self) private var model
    let target: KubernetesModel.Inspection
    @State private var memory = false
    @State private var minutes = 15

    var body: some View {
        let samples = model.history[target] ?? []
        let end = samples.last?.time ?? Date()
        let start = end.addingTimeInterval(-Double(minutes) * 60)
        let visible = samples.filter { $0.time >= start }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Metrics").font(.headline)
                Spacer()
                Picker("Time range", selection: $minutes) {
                    Text("5m").tag(5)
                    Text("15m").tag(15)
                    Text("1h").tag(60)
                }
                .labelsHidden().frame(width: 66)
                Picker("Metric", selection: $memory) {
                    Text("CPU").tag(false)
                    Text("Memory").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if let latest = visible.last {
                HStack(alignment: .firstTextBaseline) {
                    Text(value(latest), format: .number.precision(.fractionLength(memory ? 1 : 3)))
                        .font(.title2.weight(.semibold)).monospacedDigit()
                    Text(memory ? "MiB" : "cores").foregroundStyle(ClaudeTheme.textSecondary)
                    Spacer()
                    Text(latest.time, style: .time).font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                }
                Chart(visible, id: \.time) { sample in
                    AreaMark(x: .value("Time", sample.time), y: .value("Usage", value(sample)))
                        .interpolationMethod(.stepEnd)
                        .foregroundStyle(LinearGradient(colors: [ClaudeTheme.accent.opacity(0.32), ClaudeTheme.accent.opacity(0.03)],
                                                        startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Time", sample.time), y: .value("Usage", value(sample)))
                        .interpolationMethod(.stepEnd).foregroundStyle(ClaudeTheme.accent)
                    if sample.time == latest.time {
                        PointMark(x: .value("Time", sample.time), y: .value("Usage", value(sample)))
                            .foregroundStyle(ClaudeTheme.accent).symbolSize(26)
                    }
                }
                .chartXScale(domain: start...end)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute())
                    }
                }
                .chartYScale(domain: 0...max(0.001, (visible.map(value).max() ?? 0) * 1.15))
                .frame(height: 150)
                .accessibilityLabel(memory ? "Memory usage in MiB" : "CPU usage in cores")
            }
            if let message = model.metricFailures[target] {
                Label(message, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(ClaudeTheme.textSecondary)
            } else if visible.isEmpty {
                ProgressView("Reading metrics…").controlSize(.small)
            } else {
                Text(target == .cluster ? "All nodes · Samples collected by RxCode" : "Kubernetes Metrics API · Samples collected by RxCode")
                    .font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
            }
        }
    }

    private func value(_ sample: KubeSample) -> Double { memory ? sample.memory / 1048576 : sample.cpu }
}
