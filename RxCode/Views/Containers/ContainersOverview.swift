import RxCodeCore
import SwiftUI

struct ContainersOverview: View {
    @Environment(ContainersModel.self) private var model
    @Binding var section: ContainersWindow.Section

    private var host: String {
        if let host = model.status?.host {
            let prefix = model.isRemote ? "\(model.targetName) · " : ""
            return "\(prefix)\(host.operatingSystem) · \(host.architecture) · \(host.cpus) CPUs"
        }
        return model.isRemote ? "\(model.targetName) · Remote Docker" : "Local runtime"
    }

    var body: some View {
        let inventory = model.inventory
        let running = inventory.containers.filter(\.running).count
        VStack(spacing: 0) {
            ContainerHeading(icon: "chart.xyaxis.line", title: model.runtimeTitle, subtitle: host) {
                Button("Runtime", systemImage: "cpu") { section = .runtime }
            }
            ClaudeThemeDivider()
            GeometryReader { area in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        let capacity = Int((area.size.width - 40 + 12) / (132 + 12))
                        let columns = capacity >= 4 ? 4 : capacity >= 2 ? 2 : 1
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 12) {
                            count(.running, running, color: ClaudeTheme.statusSuccess)
                            count(.stopped, inventory.containers.count - running, color: ClaudeTheme.textSecondary)
                            count(.images, inventory.images.count, color: ClaudeTheme.accent)
                            count(.volumes, inventory.volumeError == nil ? inventory.volumes.count : nil, color: ClaudeTheme.statusRunning)
                        }
                        if running > 0 {
                            Text("Live usage").font(.headline)
                            ContainerUsageCharts()
                        }
                        if inventory.containers.isEmpty {
                            ContentUnavailableView {
                                Label("No Containers", systemImage: "cube")
                            } description: {
                                Text(model.isRemote
                                     ? "No Docker containers are present on \(model.targetName)."
                                     : "Run a local image or discover images on Docker Hub.")
                            } actions: {
                                Button(model.isRemote ? "Images" : "Local Images") { section = .images }
                                Button("Discover") { section = .discover }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Text("Containers").font(.headline)
                            rows
                        }
                    }
                    .padding(20)
                    .frame(minHeight: area.size.height, alignment: .top)
                }
            }
        }
    }

    private var rows: some View {
        let containers = model.inventory.containers
        return LazyVStack(spacing: 0) {
            ForEach(containers) { item in
                if item.id != containers.first?.id { ClaudeThemeDivider() }
                ContainerRow(page: .container(item.id), icon: "cube",
                             color: item.running ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary,
                             name: item.id, subtitle: item.imageDisplayName) {
                    ContainerRowStatus(item: item)
                } actions: { ContainerCommands(item: item) }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6).claudeCard()
    }

    private func count(_ page: ContainersWindow.Section, _ value: Int?, color: Color) -> some View {
        Button { section = page } label: {
            VStack(alignment: .leading, spacing: 10) {
                Label(page.rawValue, systemImage: page.icon)
                    .font(.callout.weight(.medium)).foregroundStyle(ClaudeTheme.textPrimary, color)
                HStack {
                    Text(value.map(String.init) ?? "—").font(.title.bold().monospacedDigit())
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(ClaudeTheme.textTertiary)
                }
            }.padding(14).claudeCard().contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
