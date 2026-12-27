import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// The areas of a runtime that open on their own page.
enum MachinePage: Hashable {
    case agents, projects, conversations, previews, providers, isolation, maintenance, devices
}

struct MachineView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.canRepairRuntime) private var canRepair
    @State private var repair: RuntimeRepairTarget?
    let initialMachine: ExecutionMachine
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
    @State private var renaming = false
    @State private var inviting = false
    @State private var shellSession: ShellSession?
    @State private var shellAuthFailed = false
    @State private var hasSavedSSHPassword = false
    #if os(macOS)
        @State private var activeShellConnection: SSHConnection?
        @State private var shellTask: Task<Void, Never>?
    #endif
    @State private var activity: LocalizedStringKey?
    @State private var notice: LocalizedStringKey?
    @State private var successes = 0

    private struct ShellSession: Identifiable {
        let id = UUID()
        let arguments: [String]
    }

    private var machine: ExecutionMachine {
        directory.machines.first { $0.id == initialMachine.id } ?? initialMachine
    }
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
        .sheet(isPresented: $renaming) {
            RenameRuntimeSheet(machine: machine) { name in
                try directory.rename(machine.id, to: name)
                succeed("Runtime renamed")
            }
        }
        .sensoryFeedback(.selection, trigger: renaming) { $1 }
        #if os(macOS)
            .sheet(isPresented: $inviting) { RuntimeInviteSheet(machine: machine) }
        #endif
        .sheet(isPresented: $linking, onDismiss: { Task { await load() } }) {
            RuntimeLink(machine: machine, project: project)
        }
        .sheet(item: $shellSession, onDismiss: { closeShellConnection() }) { session in
            terminal?(session.arguments)
        }
        .runtimeFeedback(activity: activity, notice: $notice, successes: successes)
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .alert(
            "Saved SSH password didn’t work",
            isPresented: $shellAuthFailed
        ) {
            Button("Open Terminal") { openDirectSSHTerminal() }
            Button("Forget Password", role: .destructive) { forgetSavedSSHPassword() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The password saved in Keychain was rejected by \(machine.name). You can sign in manually in Terminal or forget the saved password.")
        }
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
        .onChange(of: repair == nil) { _, closed in
            if closed {
                refreshSavedSSHPassword()
                Task { await load() }
            }
        }
        .onDisappear {
            #if os(macOS)
                shellTask?.cancel()
                shellTask = nil
            #endif
            closeShellConnection()
        }
        .task {
            refreshSavedSSHPassword()
            await load()
        }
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
            rename: { renaming = true },
            send: { Task { await copyAgent() } },
            test: { Task { await load(announce: true) } },
            openTerminal: terminal != nil && machine.sshHost != nil ? { openSSHTerminal() } : nil,
            canUseTouchID: canUseTouchID,
            forgetSavedPassword: hasSavedSSHPassword ? { forgetSavedSSHPassword() } : nil,
            repair: canRepair ? { repair = .init(machine: machine, failure: error) } : nil,
            invite: invite,
            unpair: { Task { await unpair() } }
        )
        .toolbar { done }
    }

    private var invite: (() -> Void)? {
        #if os(macOS)
            { inviting = true }
        #else
            nil
        #endif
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
        case .isolation:
            RuntimeIsolationView(machine: machine).toolbar { done }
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

    private var canUseTouchID: Bool {
        #if os(macOS)
            KeychainSSHPasswordStore.shared.canUseTouchID
        #else
            false
        #endif
    }

    private func refreshSavedSSHPassword() {
        #if os(macOS)
            if let account = machine.sshPasswordAccount {
                hasSavedSSHPassword = KeychainSSHPasswordStore.shared.hasPassword(for: account)
            } else {
                hasSavedSSHPassword = false
            }
        #else
            hasSavedSSHPassword = false
        #endif
    }

    private func forgetSavedSSHPassword() {
        #if os(macOS)
            if let account = machine.sshPasswordAccount {
                KeychainSSHPasswordStore.shared.delete(for: account)
                hasSavedSSHPassword = false
                succeed("Saved password removed")
            }
        #endif
    }

    private func openDirectSSHTerminal() {
        guard let host = machine.sshHost else { return }
        let arguments =
            ["-o", "StrictHostKeyChecking=yes"]
            + (machine.sshPort.map { ["-p", String($0)] } ?? [])
            + (machine.sshUser.map { ["-l", $0] } ?? []) + ["--", host]
        shellSession = ShellSession(arguments: arguments)
    }

    private func openSSHTerminal() {
        #if os(macOS)
            guard let host = machine.sshHost else { return }
            let store = KeychainSSHPasswordStore.shared
            guard let account = machine.sshPasswordAccount, store.hasPassword(for: account) else {
                openDirectSSHTerminal()
                return
            }
            guard shellTask == nil else { return }
            closeShellConnection()
            notice = nil
            activity = "Connecting to \(machine.name)…"
            shellTask = Task {
                defer {
                    activity = nil
                    shellTask = nil
                }
                do {
                    let connection = try SSHConnection(
                        host: host,
                        port: machine.sshPort.map(String.init) ?? "",
                        user: machine.sshUser ?? "",
                        method: .password,
                        keyFile: nil
                    )
                    var needsInteractivePrompt = false
                    var touchIDCancelled = false
                    var keychainError: Error?
                    do {
                        try await connection.signIn { prompt in
                            guard !Task.isCancelled else { return nil }
                            guard prompt == .password else {
                                needsInteractivePrompt = true
                                return nil
                            }
                            activity = store.canUseTouchID
                                ? "Confirm with Touch ID…"
                                : "Unlocking saved password…"
                            do {
                                let password = try await store.load(
                                    for: account,
                                    reason: "open an SSH terminal on \(connection.address)"
                                )
                                guard let password else {
                                    needsInteractivePrompt = true
                                    return nil
                                }
                                activity = "Opening SSH terminal…"
                                return password
                            } catch SSHPasswordError.authenticationCancelled {
                                touchIDCancelled = true
                                return nil
                            } catch {
                                keychainError = error
                                return nil
                            }
                        }
                    } catch is CancellationError {
                        _ = try? await connection.command("", exit: true)
                        if needsInteractivePrompt {
                            openDirectSSHTerminal()
                        } else if let keychainError {
                            self.error = keychainError.localizedDescription
                        } else if touchIDCancelled {
                            return
                        }
                        return
                    } catch is SSHAuthenticationRejectedError {
                        _ = try? await connection.command("", exit: true)
                        shellAuthFailed = true
                        return
                    } catch {
                        _ = try? await connection.command("", exit: true)
                        if !Task.isCancelled { self.error = error.localizedDescription }
                        return
                    }
                    guard !Task.isCancelled else {
                        _ = try? await connection.command("", exit: true)
                        return
                    }
                    activeShellConnection = connection
                    shellSession = ShellSession(arguments: connection.terminalArguments)
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
        #else
            openDirectSSHTerminal()
        #endif
    }

    private func closeShellConnection() {
        #if os(macOS)
            guard let connection = activeShellConnection else { return }
            activeShellConnection = nil
            Task { _ = try? await connection.command("", exit: true) }
        #endif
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
            let id = parts.first ?? ""
            if let match = status?.installed.first(where: { $0 == .acp(id) }) {
                provider = match
            } else if id.lowercased().contains("opencode") {
                provider = .opencode
            } else {
                error = "Install the matching ACP client on this machine first."
                return
            }
            let value = parts.dropFirst().joined(separator: "::")
            model = value.isEmpty ? nil : value
        default:
            error = "This provider is unavailable on Linux. Choose Codex, Claude Code or an installed ACP client."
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
    var rename: () -> Void = {}
    var send: () -> Void = {}
    var test: () -> Void = {}
    var openTerminal: (() -> Void)?
    var canUseTouchID = false
    var forgetSavedPassword: (() -> Void)?
    var repair: (() -> Void)?
    var invite: (() -> Void)?
    var unpair: () -> Void = {}
    @State private var confirmingSend = false
    @State private var confirmingUnpair = false
    @State private var confirmingForgetPassword = false
    @State private var copied = false

    private static let lingerCommand = "sudo loginctl enable-linger \"$USER\""
    private var online: Bool { route != nil }

    var body: some View {
        Form {
            Section {
                MachineHeader(machine: machine, status: status, online: online, rename: rename)
                if let status { metrics(status) }
            }
            if status?.lingers == false { Section { lingerWarning } }
            if let isolation = status?.isolation, isolation.blocksJobs { Section { dockerWarning(isolation) } }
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
                if let forgetSavedPassword {
                    RuntimeRow(
                        symbol: canUseTouchID ? "touchid" : "key.fill",
                        title: "SSH Password",
                        detail: String(
                            localized: canUseTouchID
                                ? "Saved in Keychain — unlocks with Touch ID"
                                : "Saved in Keychain",
                            bundle: .module)
                    ) {
                        glassButton("Forget…") { confirmingForgetPassword = true }
                            .confirmationDialog(
                                "Forget saved SSH password for \(machine.name)?",
                                isPresented: $confirmingForgetPassword,
                                titleVisibility: .visible
                            ) {
                                Button("Forget Password", role: .destructive, action: forgetSavedPassword)
                            } message: {
                                Text("You’ll need to type your password the next time you connect over SSH.")
                            }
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
                if let isolation = status?.isolation {
                    NavigationLink(value: MachinePage.isolation) {
                        RuntimeRow(symbol: "cube.transparent", title: "Job Isolation") {
                            Text(isolation.enabled ? "Docker" : "Off")
                        }
                    }
                    .disabled(!online || !allows(.maintenance))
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
                if let invite, allows(.devices) {
                    let supported = status?.invites == true
                    RuntimeRow(
                        symbol: "qrcode", title: "Pair a Phone or Tablet",
                        detail: supported
                            ? String(localized: "Works even when this Mac is off", bundle: .module)
                            : String(localized: "Update the runtime to pair from this Mac", bundle: .module)
                    ) {
                        if supported { glassButton("Show QR Code…", action: invite).disabled(!online) }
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

    private func dockerWarning(_ isolation: RuntimeIsolation) -> some View {
        NavigationLink(value: MachinePage.isolation) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ClaudeTheme.statusWarning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("New jobs can’t start").fontWeight(.medium)
                    Text(
                        isolation.docker == .missing
                            ? "Jobs run in Docker, but it isn’t installed on this server. Set it up or turn off isolation."
                            : "Jobs run in Docker, but this runtime can’t reach it. Start Docker, give the Linux user access, or turn off isolation.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)
        }
        .disabled(!online || !allows(.maintenance))
    }

    private var lingerWarning: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ClaudeTheme.statusWarning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("May stop after logout").fontWeight(.medium)
                if repair == nil {
                    Text("To keep agents running after you sign out of Linux, run this on the server:")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: Self.lingerCommand).font(.callout.monospaced()).textSelection(.enabled)
                } else {
                    Text("Linux stops this runtime when you sign out of the server. RxCode can keep it running.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let repair {
                glassButton("Keep Running…", action: repair)
            } else {
                copyLingerCommand
            }
        }
        .padding(.vertical, 2)
    }

    private var copyLingerCommand: some View {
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
