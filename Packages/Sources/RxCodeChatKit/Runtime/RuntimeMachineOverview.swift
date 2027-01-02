import RuntimeProtocol
import RxCodeCore
import SwiftUI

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
    var openDocker: (() -> Void)?
    var openKubernetes: (() -> Void)?
    var canUseTouchID = false
    var forgetSavedPassword: (() -> Void)?
    var repair: (() -> Void)?
    var deploy: (() -> Void)?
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
            if allows(.isolation), let isolation = status?.isolation, isolation.blocksJobs { Section { dockerWarning(isolation) } }
            if let sending, allows(.agents), allows(.manageAgents) { Section { sendRow(sending) } }
            if allows(.agents) || allows(.projects) || allows(.conversations) || (allows(.previews) && previews > 0)
                || (openDocker != nil && allows(.docker)) || (openKubernetes != nil && allows(.kubernetes)) {
                Section("Workspace") {
                    if allows(.agents) {
                        pageRow("Agents", "person.crop.circle", .agents, count: agents)
                    }
                    if allows(.projects) {
                        pageRow("Projects", "folder", .projects, count: projects)
                    }
                    if allows(.conversations) {
                        pageRow("Conversations", "bubble.left.and.bubble.right", .conversations,
                                count: conversations, pending: status?.pending ?? 0)
                    }
                    if allows(.previews) && previews > 0 {
                        pageRow("Private Previews", "globe", .previews, count: previews)
                    }
                    if let openDocker, allows(.docker) {
                        RuntimeRow(symbol: "shippingbox", title: "Docker Containers") {
                            glassButton("Open", action: openDocker).disabled(!online)
                        }
                    }
                    if let openKubernetes, allows(.kubernetes) {
                        RuntimeRow(symbol: "helm", title: "Kubernetes") {
                            glassButton("Open", action: openKubernetes).disabled(!online)
                        }
                    }
                }
            }
            Section("Connection") {
                RuntimeRow(
                    symbol: "lock.shield", title: "Route",
                    detail: route ?? String(localized: "Offline", bundle: .module)
                ) {
                    glassButton("Test Connection", action: test)
                }
                if route == "Encrypted relay" {
                    RelayStatusLabel(machineID: machine.id).id(machine.id)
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
                if let deploy {
                    RuntimeRow(
                        symbol: "arrow.up.doc", title: "Local Runtime Build",
                        detail: String(localized: "Install a test archive from this Mac over SSH", bundle: .module)
                    ) {
                        glassButton("Deploy Local Build…", action: deploy)
                    }
                }
                if let status, allows(.clients) {
                    NavigationLink(value: MachinePage.providers) {
                        RuntimeRow(symbol: "shippingbox", title: "Coding Agents") {
                            Text(
                                status.installed.isEmpty
                                    ? String(localized: "None installed", bundle: .module)
                                    : status.installed.map(\.name).formatted(.list(type: .and)))
                        }
                    }
                    .disabled(!online)
                }
                if allows(.resources) {
                    pageRow("Skills", "puzzlepiece.extension", .skills, count: nil)
                    pageRow("MCP Servers", "server.rack", .mcp, count: nil)
                }
                if allows(.isolation), let isolation = status?.isolation {
                    NavigationLink(value: MachinePage.isolation) {
                        RuntimeRow(symbol: "cube.transparent", title: "Job Isolation") {
                            Text(isolation.enabled ? "Docker" : "Off")
                        }
                    }
                    .disabled(!online)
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
                if let invite, allows(.invites) {
                    RuntimeRow(
                        symbol: "qrcode", title: "Pair a Phone or Tablet",
                        detail: String(localized: "Works even when this Mac is off", bundle: .module)
                    ) {
                        glassButton("Show QR Code…", action: invite).disabled(!online)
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
        .navigationTitle("Runtime")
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
        .disabled(!online)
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
                    Text("Linux stops this runtime when you sign out of the server. Flowcy can keep it running.")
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
                .disabled(!online)
                .confirmationDialog(
                    "Send \(name) to \(machine.name)?", isPresented: $confirmingSend, titleVisibility: .visible
                ) {
                    Button("Send Agent", action: send)
                } message: {
                    Text(
                        "This sends the name, avatar, personality, instructions and model, and replaces the remote profile. Local history stays on this device."
                    )
                }
        }
    }

    private func glassButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        #if os(macOS)
            Button(title, action: action).buttonStyle(.bordered).buttonBorderShape(.capsule)
        #else
            Button(title, action: action).runtimeGlassButton()
        #endif
    }

    private func pageRow(
        _ title: LocalizedStringKey, _ symbol: String, _ page: MachinePage, count: Int?,
        pending: Int = 0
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
        .disabled(!online)
    }

    private func allows(_ feature: RuntimeCapability) -> Bool {
        status?.allows(feature) == true
    }

    private var address: String {
        (machine.sshUser.map { $0 + "@" } ?? "") + (machine.sshHost ?? "")
            + (machine.sshPort.map { ":\($0)" } ?? "")
    }
}
