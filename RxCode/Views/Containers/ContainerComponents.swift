import RxCodeCore
import SwiftUI

enum ContainerPanel: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case resources = "Resources"
    case logs = "Logs"
    case exec = "Exec"
    var id: Self { self }
}

struct ContainerHeading<Actions: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                identity
                Spacer(minLength: 8)
                actions()
            }
            VStack(alignment: .leading, spacing: 12) {
                identity
                HStack { actions() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
    }

    private var identity: some View {
        HStack(spacing: 12) {
            ContainerSymbol(icon: icon, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title2.bold()).lineLimit(1).truncationMode(.middle).help(title)
                Text(subtitle).font(.callout).foregroundStyle(ClaudeTheme.textSecondary).lineLimit(1).truncationMode(.middle).help(subtitle)
            }
        }
    }
}

struct ContainerSymbol: View {
    let icon: String
    var color: Color = ClaudeTheme.accent
    var size: CGFloat = 34
    var body: some View {
        Image(systemName: icon).font(.system(size: size * 0.48, weight: .medium))
            .foregroundStyle(color).frame(width: size, height: size)
            .background(color.opacity(0.11), in: .rect(cornerRadius: size / 4))
    }
}

struct ContainerSearch: View {
    let prompt: String
    @Binding var query: String
    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(ClaudeTheme.textSecondary)
            TextField(prompt, text: $query).textFieldStyle(.plain)
            if !query.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
        }
        .padding(8).background(ClaudeTheme.inputBackground, in: .rect(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ClaudeTheme.inputBorder).allowsHitTesting(false))
    }
}

struct ContainerBadge: View {
    let text: String
    var color: Color = ClaudeTheme.textSecondary
    var body: some View {
        Text(text).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(color).background(color.opacity(0.1), in: .capsule).help(text)
    }
}

struct ContainerRow<Info: View, Actions: View>: View {
    @Environment(ContainersModel.self) private var model
    let page: ContainersModel.Page
    let icon: String
    var color: Color = ClaudeTheme.accent
    let name: String
    let subtitle: String
    @ViewBuilder var info: () -> Info
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 14) {
            Button { model.inspect(page) } label: {
                HStack(spacing: 12) {
                    ContainerSymbol(icon: icon, color: color)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name).font(.headline).help(name)
                        Text(subtitle).font(.callout).foregroundStyle(ClaudeTheme.textSecondary).help(subtitle)
                    }.lineLimit(1).truncationMode(.middle)
                    Spacer()
                    info()
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu("Actions", systemImage: "ellipsis.circle", content: actions)
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Actions")
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .contextMenu(menuItems: actions)
        .background {
            if model.selection?.page.matches(page) == true {
                RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusSmall)
                    .fill(ClaudeTheme.sidebarItemSelected).padding(.horizontal, -6)
            }
        }
    }
}

struct ContainerRowStatus: View {
    @Environment(ContainersModel.self) private var model
    let item: ManagedContainerInfo

    var body: some View {
        if !model.inspectorPresented, item.running, let sample = model.monitor.latest[item.statsKey] {
            metric("CPU", sample.cpu)
            metric("Memory", containerBytes(sample.memoryUsageBytes))
        }
        ContainerBadge(text: item.state.capitalized, color: item.running ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
            Text(value).monospacedDigit()
        }.frame(width: 78, alignment: .trailing)
    }
}

struct ContainerCommands: View {
    @Environment(ContainersModel.self) private var model
    let item: ManagedContainerInfo
    var body: some View {
        Button("Overview", systemImage: "info.circle") { model.inspect(.container(item.id)) }
        Button("View Logs", systemImage: "text.alignleft") { model.inspect(.container(item.id, .logs)) }
        Button("Resources", systemImage: "chart.xyaxis.line") { model.inspect(.container(item.id, .resources)) }
        if !model.isRemote {
            Button("Exec", systemImage: "terminal") { model.inspect(.container(item.id, .exec)) }.disabled(!item.running)
        }
        if model.canMutate {
            Divider()
            if item.running {
                Button("Restart…", systemImage: "arrow.clockwise") { model.sheet = .action(.restart(item)) }
                Button("Stop…", systemImage: "stop") { model.sheet = .action(.stop(item)) }
            } else if item.isStopped {
                Button("Start…", systemImage: "play") { model.sheet = .action(.start(item)) }
                if !model.isRemote, let image = model.inventory.image(for: item.reference), item.needsRecreation(with: image) {
                    Button("Recreate…") { model.sheet = .action(.recreate(item, with: image, name: "")) }
                }
                Button("Delete…", systemImage: "trash", role: .destructive) { model.sheet = .action(.delete(item)) }
            }
        }
        Divider()
        ContainerCopy(label: "Copy Name", value: item.id)
    }
}

struct ContainerImageCommands: View {
    @Environment(ContainersModel.self) private var model
    let image: LocalContainerImage
    var body: some View {
        Button("View Image", systemImage: "info.circle") { model.inspect(.local(image.reference)) }
        if !model.isRemote {
            Button("Run…", systemImage: "play") { model.sheet = .action(.run(image, name: "")) }
        }
        Button("Browse Registry Tags", systemImage: "tag") { model.inspect(.tags(image.reference)) }
        if !model.isRemote {
            Button("Add Local Tag…", systemImage: "tag.circle") { model.sheet = .action(.tag(image, as: image.reference)) }
        }
        Divider()
        if model.canMutate {
            Button("Pull…", systemImage: "arrow.down.circle") { model.sheet = .action(.pull(image.reference)) }
            if !model.isRemote {
                Button("Publish…", systemImage: "arrow.up.circle") { model.sheet = .action(.publish(image, to: image.reference)) }
            }
        }
        ContainerCopy(label: "Copy Reference", value: image.id)
        ContainerCopy(label: "Copy Digest", value: image.digest)
        if model.canMutate {
            Divider()
            Button("Remove Image…", systemImage: "trash", role: .destructive) { model.sheet = .action(.removeImage(image)) }
        }
    }
}

struct ContainerCopy: View {
    let label: String
    let value: String
    var body: some View {
        Button(label, systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
    }
}
