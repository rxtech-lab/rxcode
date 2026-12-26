import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// The areas of a runtime that open on their own page.
enum MachinePage: Hashable {
    case agents, projects, conversations, previews, providers, maintenance, devices
}

struct MachineView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.canRepairRuntime) private var canRepair
    @State private var repair: RuntimeRepairTarget?
    let machine: ExecutionMachine
    var terminal: (([String]) -> AnyView)?
    var profile: AgentProfile?
    var config: TaskAgentConfig?
    var project: Project?
    var task: ProjectTask?
    private let directory = RuntimeDirectory.shared
    @State private var agents: [RuntimeAgent] = []
    @State private var folders: [RuntimeWorkspace] = []
    @State private var runs: [RuntimeRun] = []
    @State private var ports: [UInt16] = []
    @State private var loaded = false
    @State private var error: String?
    @State private var linking = false
    @State private var shell = false
    @State private var activity: LocalizedStringKey?
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0

    private var status: RuntimeStatus? { directory.statuses[machine.id] }
    private var route: String? { directory.routes[machine.id] }

    var body: some View {
        NavigationStack {
            Group {
                if task != nil {
                    // Opened from a task card: choosing the project is the whole job.
                    page(.projects)
                } else {
                    overview
                }
            }
            .navigationDestination(for: MachinePage.self) { page($0) }
        }
        .sheet(isPresented: $linking, onDismiss: { Task { await load() } }) {
            RuntimeLink(machine: machine, project: project)
        }
        .sheet(isPresented: $shell) {
            if let host = machine.sshHost {
                terminal?(
                    ["-o", "StrictHostKeyChecking=yes"]
                        + (machine.sshPort.map { ["-p", String($0)] } ?? [])
                        + (machine.sshUser.map { ["-l", $0] } ?? []) + ["--", host])
            }
        }
        .runtimeFeedback(activity: activity, notice: $notice, successes: successes)
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .alert(
            "Runtime unavailable",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            if canRepair {
                Button("Fix with Agent…") { repair = .init(machine: machine, failure: error) }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .runtimeRepair($repair)
        .onChange(of: repair == nil) { _, closed in if closed { Task { await load() } } }
        .task { await load() }
        .runtimeSize()
    }

    private var overview: some View {
        MachineOverview(
            machine: machine, status: status, route: route,
            agents: loaded ? agents.count : nil,
            projects: loaded ? folders.count : nil,
            conversations: loaded ? conversations.count : nil,
            previews: ports.count,
            sending: profile?.displayName,
            send: { Task { await copyAgent() } },
            test: { Task { await load(announce: true) } },
            openTerminal: terminal != nil && machine.sshHost != nil ? { shell = true } : nil,
            repair: canRepair ? { repair = .init(machine: machine, failure: error) } : nil,
            unpair: { Task { await unpair() } }
        )
        .toolbar { done }
    }

    @ViewBuilder private func page(_ page: MachinePage) -> some View {
        switch page {
        case .agents:
            MachineAgents(machine: machine, agents: agents, runs: runs).toolbar { done }
        case .projects:
            MachineProjects(
                machine: machine, folders: folders, agents: agents, task: task, online: route != nil,
                add: { linking = true }
            ).toolbar { done }
        case .conversations:
            MachineConversations(machine: machine, runs: conversations, agents: agents, folders: folders)
                .toolbar { done }
        case .previews:
            MachinePreviews(machine: machine, ports: ports).toolbar { done }
        case .providers:
            RemoteConfiguration(machine: machine, kind: nil).navigationTitle("Coding Agents").toolbar { done }
        case .maintenance:
            RuntimeMaintenance(machine: machine)
        case .devices:
            RuntimeAccess(machine: machine)
        }
    }

    private var done: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
    }

    private var conversations: [RuntimeRun] {
        let parents = Set(runs.compactMap { $0.submission.parent })
        return runs.reversed().filter { !parents.contains($0.id) }
    }

    private func load(announce: Bool = false) async {
        notice = nil
        activity = "Connecting to \(machine.name)…"
        defer { activity = nil }
        do {
            try await directory.refresh(machine)
            if status?.permissions.contains(.previews) == true {
                ports = try await directory.request(.preview(.list), on: machine).ports ?? []
            }
            if status?.permissions.contains(.projects) == true {
                agents = try await directory.request(.agents, on: machine).agents ?? []
                folders = try await directory.request(.workspaces, on: machine).workspaces ?? []
                if status?.permissions.contains(.execute) == true {
                    runs = try await directory.request(.runs, on: machine).runs ?? []
                }
            }
            loaded = true
            if announce { succeed("Connection works") }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func succeed(_ message: LocalizedStringKey) {
        notice = message
        successes += 1
    }

    private func unpair() async {
        activity = "Unpairing \(machine.name)…"
        defer { activity = nil }
        do {
            try await directory.forget(machine)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func copyAgent() async {
        guard let profile, let config else { return }
        let provider: RuntimeProvider
        var model = config.model
        switch config.provider {
        case .codex: provider = .codex
        case .claudeCode: provider = .claude
        case .acp:
            let parts = (config.model ?? "").components(separatedBy: "::")
            guard parts.first?.lowercased().contains("opencode") == true else {
                error = "Only OpenCode is supported for ACP on this runtime."
                return
            }
            provider = .opencode
            let value = parts.dropFirst().joined(separator: "::")
            model = value.isEmpty ? nil : value
        default:
            error = "This provider is unavailable on Linux. Choose Codex, Claude Code or OpenCode."
            return
        }
        let instructions = [
            "Tone: " + profile.tone.rawValue, profile.personality, profile.instructions,
        ].joined(separator: "\n")
        let agent = RuntimeAgent(
            id: profile.id, name: profile.displayName, instructions: instructions, provider: provider,
            model: model)
        activity = "Sending \(profile.displayName)…"
        do {
            _ = try await directory.request(.saveAgent(agent), on: machine)
            await load()
            if error == nil { succeed("Agent sent") }
        } catch {
            activity = nil
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Overview

/// Shows one runtime from plain values, so it renders without a connection.
struct MachineOverview: View {
    let machine: ExecutionMachine
    let status: RuntimeStatus?
    let route: String?
    /// Counts stay nil until the runtime has answered.
    var agents: Int?
    var projects: Int?
    var conversations: Int?
    var previews = 0
    var sending: String?
    var send: () -> Void = {}
    var test: () -> Void = {}
    var openTerminal: (() -> Void)?
    var repair: (() -> Void)?
    var unpair: () -> Void = {}
    @State private var confirmingSend = false
    @State private var confirmingUnpair = false
    @State private var copied = false

    private static let lingerCommand = "sudo loginctl enable-linger \"$USER\""
    private var online: Bool { route != nil }

    var body: some View {
        Form {
            Section {
                MachineHeader(machine: machine, status: status, online: online)
                if let status { metrics(status) }
            }
            if status?.lingers == false { Section { lingerWarning } }
            if let sending { Section { sendRow(sending) } }
            Section("Workspace") {
                pageRow("Agents", "person.crop.circle", .agents, count: agents, needs: .projects)
                pageRow("Projects", "folder", .projects, count: projects, needs: .projects)
                pageRow(
                    "Conversations", "bubble.left.and.bubble.right", .conversations, count: conversations,
                    needs: .execute, pending: status?.pending ?? 0)
                if previews > 0 {
                    pageRow("Private Previews", "globe", .previews, count: previews, needs: .previews)
                }
            }
            Section("Connection") {
                RuntimeRow(
                    symbol: "lock.shield", title: "Route",
                    detail: route ?? String(localized: "Offline", bundle: .module)
                ) {
                    glassButton("Test Connection", action: test)
                }
                if let openTerminal {
                    RuntimeRow(symbol: "terminal", title: "SSH", detail: address) {
                        glassButton("Open SSH Terminal", action: openTerminal)
                    }
                }
                if let repair {
                    RuntimeRow(
                        symbol: "wrench.and.screwdriver", title: "Repair or Update",
                        detail: String(localized: "Works over SSH, even when the relay is down", bundle: .module)
                    ) {
                        glassButton("Repair…", action: repair)
                    }
                }
            }
            Section("Manage") {
                if let status {
                    NavigationLink(value: MachinePage.providers) {
                        RuntimeRow(symbol: "shippingbox", title: "Coding Agents") {
                            Text(
                                status.installed.isEmpty
                                    ? String(localized: "None installed", bundle: .module)
                                    : status.installed.map(\.name).formatted(.list(type: .and)))
                        }
                    }
                    .disabled(!online || !allows(.agents))
                }
                if allows(.maintenance) {
                    NavigationLink(value: MachinePage.maintenance) {
                        RuntimeRow(symbol: "arrow.triangle.2.circlepath", title: "Runtime Version and Updates") {
                            Text(verbatim: status?.version ?? "")
                        }
                    }
                } else if let status {
                    RuntimeRow(symbol: "arrow.triangle.2.circlepath", title: "Runtime Version") {
                        Text(verbatim: status.version)
                    }
                }
                if allows(.devices) {
                    NavigationLink(value: MachinePage.devices) {
                        RuntimeRow(symbol: "key", title: "Paired Devices and Permissions") { EmptyView() }
                    }
                    .disabled(!online)
                }
            }
            Section {
                Button("Unpair…", role: .destructive) { confirmingUnpair = true }
                    .disabled(!online)
                    .confirmationDialog(
                        "Unpair from \(machine.name)?", isPresented: $confirmingUnpair, titleVisibility: .visible
                    ) {
                        Button("Unpair", role: .destructive, action: unpair)
                    } message: {
                        Text("This device loses access. Projects and conversations stay on the server.")
                    }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Linux Runtime")
        .sensoryFeedback(.selection, trigger: confirmingUnpair)
        .sensoryFeedback(.success, trigger: copied) { $1 }
    }

    private func metrics(_ status: RuntimeStatus) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 104), spacing: 12, alignment: .leading)],
            alignment: .leading, spacing: 12
        ) {
            metric("Processor", Text("\(status.cores) CPUs"))
            metric("Memory", Text(Int64(clamping: status.memory), format: .byteCount(style: .memory)))
            if let disk = status.availableDisk {
                metric("Disk free", Text(Int64(clamping: disk), format: .byteCount(style: .file)))
            }
            metric("Running now", Text(status.active, format: .number))
        }
        .padding(.vertical, 4)
    }

    private func metric(_ title: LocalizedStringKey, _ value: Text) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            value.font(.title3.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }

    private var lingerWarning: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ClaudeTheme.statusWarning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("May stop after logout").fontWeight(.medium)
                Text("To keep agents running after you sign out of Linux, run this on the server:")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: Self.lingerCommand).font(.callout.monospaced()).textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.lingerCommand, forType: .string)
                #else
                    UIPasteboard.general.string = Self.lingerCommand
                #endif
                copied = true
            }
            .buttonStyle(.borderless)
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        }
        .padding(.vertical, 2)
    }

    private func sendRow(_ name: String) -> some View {
        RuntimeRow(symbol: "paperplane", title: "Send \(name) to this runtime") {
            glassButton("Send…") { confirmingSend = true }
                .disabled(!online || !allows(.agents))
                .confirmationDialog(
                    "Send \(name) to \(machine.name)?", isPresented: $confirmingSend, titleVisibility: .visible
                ) {
                    Button("Send Agent", action: send)
                } message: {
                    Text(
                        "This sends the name, personality, instructions and model, and replaces the remote profile. Local history stays on this device."
                    )
                }
        }
    }

    private func glassButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(title, action: action).runtimeGlassButton()
    }

    private func pageRow(
        _ title: LocalizedStringKey, _ symbol: String, _ page: MachinePage, count: Int?,
        needs permission: RuntimePermission, pending: Int = 0
    ) -> some View {
        NavigationLink(value: page) {
            RuntimeRow(symbol: symbol, title: title) {
                HStack(spacing: 8) {
                    if pending > 0 {
                        Text("\(pending) awaiting approval").foregroundStyle(ClaudeTheme.statusWarning)
                    }
                    if let count { Text(count, format: .number).monospacedDigit() }
                }
            }
        }
        .disabled(!allows(permission))
    }

    private func allows(_ permission: RuntimePermission) -> Bool {
        status?.permissions.contains(permission) == true
    }

    private var address: String {
        (machine.sshUser.map { $0 + "@" } ?? "") + (machine.sshHost ?? "")
            + (machine.sshPort.map { ":\($0)" } ?? "")
    }
}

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

    var body: some View {
        HStack(spacing: 14) {
            RuntimeIcon(symbol: "server.rack", size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(status?.name ?? machine.name).font(.title2.weight(.semibold)).lineLimit(1)
                if let status {
                    Text(verbatim: "\(status.system) · \(status.architecture)")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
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

private struct MachineAgents: View {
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

private struct MachineConversations: View {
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

private struct MachinePreviews: View {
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
