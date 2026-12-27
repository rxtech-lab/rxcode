import RuntimeProtocol
import RxCodeCore
import SwiftUI

// MARK: - Shared pieces

struct RuntimeIcon: View {
    let symbol: String
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.44, weight: .medium)).foregroundStyle(.tint)
            .frame(width: size, height: size)
            .background(.tint.opacity(0.12), in: .rect(cornerRadius: size * 0.26))
            .accessibilityHidden(true)
    }
}

/// An icon tile, a title with an optional detail line, and trailing content.
struct RuntimeRow<Trailing: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    var detail: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            RuntimeIcon(symbol: symbol, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(verbatim: detail).font(.callout).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            trailing.foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct MachineHeader: View {
    let machine: ExecutionMachine
    let status: RuntimeStatus?
    let online: Bool
    var rename: (() -> Void)?

    var body: some View {
        HStack(spacing: 14) {
            RuntimeIcon(symbol: "server.rack", size: 48)
            VStack(alignment: .leading, spacing: 3) {
                if let rename {
                    Button(action: rename) {
                        HStack(spacing: 6) {
                            title
                            Image(systemName: "pencil").foregroundStyle(.tint)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Rename Runtime")
                    .accessibilityValue(machine.name)
                    .help("Rename Runtime")
                } else {
                    title
                }
                if let status {
                    Text(verbatim: "\(status.system) · \(status.architecture)")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().frame(width: 7, height: 7)
                    Text(online ? "Online" : "Offline")
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(online ? ClaudeTheme.statusSuccess : Color.secondary)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(
                    (online ? ClaudeTheme.statusSuccess : Color.secondary).opacity(0.12), in: .capsule)
                if !online, let date = machine.lastContact {
                    Text("Seen \(date, format: .relative(presentation: .named))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var title: some View {
        Text(verbatim: machine.name).font(.title2.weight(.semibold)).lineLimit(2)
    }
}

extension View {
    /// Clear glass for row actions. The app's accent tint would fill every one of them.
    func runtimeGlassButton() -> some View {
        buttonStyle(.glass).buttonBorderShape(.capsule).tint(nil)
    }

    /// Shows progress, then a short confirmation, on glass above the page.
    func runtimeFeedback(
        activity: LocalizedStringKey?, notice: Binding<LocalizedStringKey?>, successes: Int
    ) -> some View {
        overlay {
            if let activity {
                ProgressView(activity).padding(20).glassEffect(.regular, in: .rect(cornerRadius: 20))
            } else if let message = notice.wrappedValue {
                Label(message, systemImage: "checkmark.circle.fill").padding(.horizontal, 18).padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: activity != nil || notice.wrappedValue != nil)
        .sensoryFeedback(.success, trigger: successes)
        .task(id: successes) {
            guard notice.wrappedValue != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { notice.wrappedValue = nil }
        }
    }
}

// MARK: - Pages

struct MachineAgents: View {
    let machine: ExecutionMachine
    let agents: [RuntimeAgent]
    let runs: [RuntimeRun]

    var body: some View {
        Group {
            if agents.isEmpty {
                ContentUnavailableView(
                    "No agents yet", systemImage: "person.crop.circle",
                    description: Text("Open an agent in RxCode and choose Run on to send it to \(machine.name)."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach(agents) { agent in
                        NavigationLink {
                            RuntimeChat(
                                machine: machine, agent: agent, workspace: nil,
                                initial: runs.last(where: { run in
                                    run.submission.agent == agent.id && run.submission.workspace == nil
                                        && run.submission.provider == agent.provider
                                        && run.submission.model == agent.model
                                        && (run.phase.active || run.session != nil)
                                }))
                        } label: {
                            Label {
                                Text(agent.name)
                                Text([agent.provider.name, agent.model].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            } icon: {
                                Image(systemName: "person.crop.circle")
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("Agents")
    }
}

struct MachineProjects: View {
    let machine: ExecutionMachine
    let folders: [RuntimeWorkspace]
    let agents: [RuntimeAgent]
    var task: ProjectTask?
    let online: Bool
    let add: () -> Void

    var body: some View {
        Group {
            if folders.isEmpty {
                ContentUnavailableView {
                    Label("No projects yet", systemImage: "folder")
                } description: {
                    Text("Clone a repository or link a folder that is already on \(machine.name).")
                } actions: {
                    Button("Add Project…", action: add).buttonStyle(.glassProminent).buttonBorderShape(.capsule).disabled(!online)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    Section {
                        ForEach(folders) { folder in
                            NavigationLink {
                                RuntimeChat(
                                    machine: machine, agent: nil, workspace: folder, initial: nil, task: task,
                                    availableAgents: agents)
                            } label: {
                                Label {
                                    Text(URL(filePath: folder.path).lastPathComponent)
                                    Text(folder.path).lineLimit(1).truncationMode(.middle)
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text(detail(folder)).font(.caption).foregroundStyle(.secondary)
                                } icon: {
                                    Image(systemName: "folder")
                                }
                            }
                        }
                    } header: {
                        if let task {
                            Text(
                                "Choose where to run “\(task.title)”. Review the prompt before sending. The board status stays unchanged."
                            )
                            .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        Button("Add Project…", systemImage: "plus", action: add).disabled(!online)
                    }
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("Projects")
    }

    private func detail(_ folder: RuntimeWorkspace) -> String {
        [
            folder.branch, folder.revision.map { String($0.prefix(10)) },
            folder.dirty ? String(localized: "Modified", bundle: .module) : nil,
        ]
        .compactMap { $0 }.joined(separator: " · ")
    }
}

struct MachineConversations: View {
    let machine: ExecutionMachine
    let runs: [RuntimeRun]
    let agents: [RuntimeAgent]
    let folders: [RuntimeWorkspace]

    var body: some View {
        Group {
            if runs.isEmpty {
                ContentUnavailableView(
                    "No conversations yet", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Open a project or an agent to start working on \(machine.name)."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach(runs) { run in
                        NavigationLink {
                            RuntimeChat(
                                machine: machine, agent: agents.first { $0.id == run.submission.agent },
                                workspace: folders.first { $0.id == run.submission.workspace }, initial: run)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(run.submission.prompt).lineLimit(2)
                                HStack(spacing: 4) {
                                    Text(verbatim: "\(run.submission.provider.name) ·")
                                    Text(verbatim: run.phase.rawValue.capitalized)
                                        .foregroundStyle(color(run.phase))
                                    Text(verbatim: "·")
                                    Text(run.created, format: .relative(presentation: .named))
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("Conversations")
    }

    private func color(_ phase: RuntimeRun.Phase) -> Color {
        switch phase {
        case .accepted, .running: ClaudeTheme.statusRunning
        case .waiting: ClaudeTheme.statusWarning
        case .failed: ClaudeTheme.statusError
        case .completed, .interrupted: .secondary
        }
    }
}

struct MachinePreviews: View {
    let machine: ExecutionMachine
    let ports: [UInt16]

    var body: some View {
        Form {
            ForEach(ports, id: \.self) { port in
                NavigationLink {
                    PrivatePreview(machine: machine, port: port)
                } label: {
                    Label("localhost:\(String(port))", systemImage: "globe")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Private Previews")
    }
}

#if DEBUG
    #Preview("Runtime overview") {
        NavigationStack {
            MachineOverview(
                machine: .init(
                    id: "preview", direct: nil, relay: nil, name: "home-server", sshHost: "server.example",
                    sshUser: "ubuntu"),
                status: .init(
                    name: "home-server", system: "Ubuntu 26.04.1 LTS", architecture: "x86_64", version: "0.1.0",
                    cores: 2, memory: 8_326_000_000, uptime: 86400, availableDisk: 100_820_000_000, active: 0,
                    pending: 0, installed: [], permissions: Set(RuntimePermission.allCases), lingers: false),
                route: "Encrypted relay", agents: 0, projects: 0, conversations: 0, openTerminal: {}, repair: {}
            )
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {} } }
        }
        .runtimeSize()
    }

    #Preview("Runtime projects, empty") {
        NavigationStack {
            MachineProjects(
                machine: .init(id: "preview", direct: nil, relay: nil, name: "home-server"),
                folders: [], agents: [], online: true, add: {})
        }
        .runtimeSize()
    }
#endif
