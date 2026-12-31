import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// The terminal window owns the connection until the shell exits or the window closes.
public typealias OpenRuntimeTerminal = @MainActor (
    _ machine: String, _ arguments: [String], _ disconnect: @escaping @MainActor () -> Void
) -> Void

#if os(macOS)
public struct ExecutionMachines: View {
    private let directory = RuntimeDirectory.shared
    @State private var selected: ExecutionMachine?
    @State private var adding = false
    let setup: ((@escaping () -> Void) -> AnyView)?
    let openTerminal: OpenRuntimeTerminal?
    let openDocker: (@MainActor (String) -> Void)?
    let openKubernetes: (@MainActor (String) -> Void)?

    public init(
        setup: ((@escaping () -> Void) -> AnyView)? = nil,
        openTerminal: OpenRuntimeTerminal? = nil,
        openDocker: (@MainActor (String) -> Void)? = nil,
        openKubernetes: (@MainActor (String) -> Void)? = nil
    ) {
        self.setup = setup
        self.openTerminal = openTerminal
        self.openDocker = openDocker
        self.openKubernetes = openKubernetes
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Execution machines").font(.headline)
                Spacer()
                Button("Add Runtime", systemImage: "plus", action: { adding = true }).buttonStyle(
                    .borderedProminent)
            }
            GroupBox {
                VStack(spacing: 12) {
                    HStack {
                        Image(systemName: "desktopcomputer")
                        VStack(alignment: .leading) {
                            Text("This Mac").fontWeight(.medium)
                            Text("macOS · \(localArchitecture) · Local").foregroundStyle(.secondary).font(
                                .caption)
                        }
                        Spacer()
                        Label("Available", systemImage: "circle.fill").font(.caption).foregroundStyle(
                            .green)
                    }
                    ForEach(directory.machines) { machine in
                        Divider()
                        Button {
                            selected = machine
                        } label: {
                            MachineRow(machine: machine)
                        }
                        .buttonStyle(.plain)
                    }
                }.padding(8)
            }
        }
        .sensoryFeedback(.selection, trigger: adding)
        .task(id: directory.machines.map(\.id)) {
            while !Task.isCancelled {
                for machine in directory.machines { try? await directory.refresh(machine) }
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .sheet(item: $selected) { machine in
            MachineView(
                initialMachine: machine,
                openTerminal: openTerminal,
                openDocker: openDocker,
                openKubernetes: openKubernetes
            )
        }
        .sheet(isPresented: $adding) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Connect a Linux server").font(.largeTitle.bold())
                    Text("Keep your agents running while your Mac is offline.")
                        .foregroundStyle(.secondary).padding(.bottom, 8)
                    if let setup {
                        NavigationLink {
                            setup { adding = false }
                        } label: {
                            RuntimeChoice(
                                title: "Set up over SSH",
                                subtitle: "I have a server address and a password or key.",
                                symbol: "server.rack")
                        }
                    }
                    NavigationLink {
                        RuntimePairing { _ in adding = false }
                    } label: {
                        RuntimeChoice(
                            title: "Pair Existing Runtime",
                            subtitle: "I have a pairing link from my server.", symbol: "link")
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 480, alignment: .leading)
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Add Runtime")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { adding = false } }
                }
            }
            .runtimeSize()
        }
    }

    private var localArchitecture: String {
        #if arch(arm64)
            "ARM64"
        #else
            "x86_64"
        #endif
    }
}

#else
/// Machine management is accessible from the paired workspace’s Settings tab.
public struct RemoteRuntimeSettings: View {
    @Environment(\.dismiss) private var dismiss
    private let machine: RemoteAgents.Machine

    public init(_ machine: RemoteAgents.Machine) { self.machine = machine }

    public var body: some View {
        if let host = RuntimeDirectory.shared.machines.first(where: { $0.id == machine.id }) {
            MachineView(initialMachine: host)
        } else {
            Color.clear.task { dismiss() }
        }
    }
}
#endif

extension View {
    @ViewBuilder func runtimeSize() -> some View {
        #if os(macOS)
            frame(minWidth: 560, idealWidth: 620, minHeight: 520, idealHeight: 640, maxHeight: .infinity)
        #else
            self
        #endif
    }
}

struct MachineRow: View {
    let machine: ExecutionMachine
    let directory = RuntimeDirectory.shared
    var body: some View {
        HStack {
            Image(systemName: "server.rack")
            VStack(alignment: .leading) {
                Text(machine.name).fontWeight(.medium)
                if let status = directory.statuses[machine.id] {
                    Text("\(status.system) · \(status.architecture)").font(.caption).foregroundStyle(
                        .secondary)
                }
            }
            Spacer()
            if let route = directory.routes[machine.id] {
                VStack(alignment: .trailing) {
                    Label(route, systemImage: "circle.fill").foregroundStyle(.green)
                    Text("\(directory.statuses[machine.id]?.active ?? 0) active").foregroundStyle(.secondary)
                }.font(.caption)
            } else {
                VStack(alignment: .trailing) {
                    Text("Offline")
                    if let date = machine.lastContact { Text(date, style: .relative) }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }.contentShape(Rectangle())
    }
}

/// A scanned or pasted invitation. Revalidate it when the user confirms the connection.
public struct RuntimePairingLink: Identifiable, Hashable {
    public let id = UUID()
    fileprivate let link: String

    public init?(_ url: URL) {
        guard RuntimeInvitation.isLink(url.absoluteString) else { return nil }
        link = url.absoluteString
    }

    public var invitation: RuntimeInvitation? { try? RuntimeInvitation.parse(link) }

    public func pair(onCode: (String) -> Void) async throws -> RemoteAgents.Machine {
        try await Self.pair(link, onCode: onCode)
    }

    fileprivate static func pair(_ link: String, onCode: (String) -> Void) async throws -> RemoteAgents.Machine {
        let token = try RuntimeInvitation.parse(link)
        let directory = RuntimeDirectory.shared
        let machine = ExecutionMachine(id: token.runtime, direct: token.direct, relay: token.relay, name: "Linux")
        let key = try directory.identity(machine.id)
        let reply = try await directory.request(
            .join(invitation: token.id, proof: token.proof(for: key.id)), on: machine)
        try Task.checkCancellation()
        guard let code = reply.code, code == token.confirmation(for: key.id) else {
            throw RuntimeFailure("Confirmation mismatch")
        }
        onCode(code)
        while Date() < token.expires {
            try await Task.sleep(for: .seconds(2))
            if (try? await directory.refresh(machine, pairingName: token.displayName)) != nil,
               let paired = RemoteAgents.machines.first(where: { $0.id == machine.id }) {
                try Task.checkCancellation()
                return paired
            }
        }
        throw RuntimeFailure("The invitation expired")
    }
}

#if os(macOS)
public struct RuntimePairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let invitation: RuntimePairingLink

    public init(_ invitation: RuntimePairingLink) { self.invitation = invitation }
    public var body: some View {
        NavigationStack {
            RuntimePairing(invitation) { _ in dismiss() }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }.runtimeSize()
    }
}

public struct RuntimePairing: View {
    let done: (RemoteAgents.Machine) -> Void
    @State private var link: String

    public init(_ invitation: RuntimePairingLink? = nil, done: @escaping (RemoteAgents.Machine) -> Void) {
        _link = State(initialValue: invitation?.link ?? "")
        self.done = done
    }

    @State private var code: String?
    @State private var error: String?
    @State private var attempt: UUID?
    private var working: Bool { attempt != nil }

    public var body: some View {
        Form {
            Section("Invitation") {
                Text("Run rxcode pair in your Linux terminal and paste the pairing link here.")
                SecureField("Pairing link", text: $link).disabled(working)
                if let invitation = try? RuntimeInvitation.parse(link.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    if let name = invitation.displayName { LabeledContent("Name", value: name) }
                    LabeledContent("Runtime", value: String(invitation.runtime.prefix(16))).monospacedDigit()
                    if let host = invitation.direct?.host { LabeledContent("Direct", value: host) }
                    if let host = invitation.relay?.host { LabeledContent("Relay", value: host) }
                    Text("Only connect to a runtime you trust.").foregroundStyle(.secondary)
                    Button("Connect") { attempt = UUID() }.disabled(working)
                } else if !link.isEmpty {
                    Text("Invalid or expired invitation. Generate a new pairing code and try again.")
                }
            }
            if let code {
                Section("Approve on your Mac or in the terminal only if both codes match") {
                    Text(code).font(.largeTitle.monospacedDigit()).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Pair Runtime")
        .overlay(alignment: .bottom) {
            if working { ProgressView(code == nil ? "Connecting…" : "Waiting for approval…").padding() }
        }
        .alert(
            "Pairing failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .sensoryFeedback(.selection, trigger: code) { $1 != nil }
        .sensoryFeedback(.error, trigger: error) { $1 != nil }
        .task(id: attempt) {
            guard attempt != nil else { return }
            defer {
                attempt = nil
                code = nil
            }
            do {
                let machine = try await RuntimePairingLink.pair(link.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    code = $0
                }
                done(machine)
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
#endif

public struct RuntimeDestinationPicker: View {
    let directory = RuntimeDirectory.shared
    let agent: AgentProfile?
    let artwork: (@MainActor () async throws -> Data?)?
    let config: TaskAgentConfig?
    let project: Project?
    let task: ProjectTask?
    @State private var selected: ExecutionMachine?
    public init(
        agent: AgentProfile? = nil, config: TaskAgentConfig? = nil, project: Project? = nil, task: ProjectTask? = nil,
        artwork: (@MainActor () async throws -> Data?)? = nil
    ) {
        self.agent = agent
        self.artwork = artwork
        self.config = config
        self.project = project
        self.task = task
    }
    public var body: some View {
        if !directory.machines.isEmpty {
            Menu {
                #if os(macOS)
                    Label("This Mac", systemImage: "checkmark")
                #else
                    Label("Paired Mac", systemImage: "checkmark")
                #endif
                ForEach(directory.machines) { machine in
                    Button(machine.name, systemImage: "server.rack") { selected = machine }
                        .disabled(!canSelect(machine))
                }
            } label: {
                Label("Run on", systemImage: "desktopcomputer")
            }
            .sheet(item: $selected) { machine in
                MachineView(initialMachine: machine, profile: agent, artwork: artwork, config: config, project: project, task: task)
            }
        }
    }

    private func canSelect(_ machine: ExecutionMachine) -> Bool {
        // Opening a newly paired host fetches its capabilities for the first time.
        guard let status = directory.statuses[machine.id] else { return true }
        if agent != nil { return status.allows(.agents) && status.allows(.manageAgents) }
        return status.canRunProjects
    }
}

struct RuntimeMaintenance: View {
    let machine: ExecutionMachine
    var deploy: (() -> Void)?
    let directory = RuntimeDirectory.shared
    @State private var schedule = RuntimeSchedule()
    @State private var managed = false
    @State private var busy = false
    @State private var message = ""
    @State private var confirmation: RuntimeCommand?

    var body: some View {
        Form {
            Section(machine.name) {
                LabeledContent("Installed", value: directory.statuses[machine.id]?.version ?? "Unknown")
                if let deploy {
                    Button("Deploy Local Build…", action: deploy)
                }
                if !message.isEmpty { Text(message) }
                if !managed {
                    Text("Self-update is unavailable. Use a signed installation managed by the user service.")
                }
            }
            if managed {
                Section("Stable releases") {
                    Picker("Install when idle", selection: $schedule.mode) {
                        ForEach(RuntimeSchedule.Mode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    if schedule.mode == .scheduled {
                        TextField("Time zone", text: $schedule.timeZone)
                        Stepper("Start hour  \(schedule.startHour)", value: $schedule.startHour, in: 0...23)
                        Stepper("End hour  \(schedule.endHour)", value: $schedule.endHour, in: 1...24)
                        ForEach(1...7, id: \.self) { day in
                            Toggle(
                                Calendar.current.weekdaySymbols[day - 1],
                                isOn: Binding(
                                    get: {
                                        schedule.weekdays.contains(day)
                                    },
                                    set: { selected in
                                        if selected {
                                            schedule.weekdays.insert(day)
                                        } else {
                                            schedule.weekdays.remove(day)
                                        }
                                    }))
                        }
                    }
                    Button("Save Schedule") { perform(.schedule(schedule)) }.disabled(!schedule.valid)
                    Button("Update Now…") { confirmation = .update }
                    Button("Restart…") { confirmation = .restart }
                }
            }
            Button("Refresh") { perform(.maintenance) }
        }
        .formStyle(.grouped)
        .navigationTitle("Maintenance")
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().background(.regularMaterial) } }
        .task { perform(.maintenance) }
        .confirmationDialog(
            "Restart \(machine.name) if idle?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible
        ) {
            Button("Continue") { if let confirmation { perform(confirmation) } }
        }
    }

    func perform(_ command: RuntimeCommand) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let reply = try await directory.request(command, on: machine)
                if let value = reply.schedule {
                    schedule = value
                    managed = reply.managed == true
                    message = reply.code ?? ""
                } else {
                    message = "Request accepted. Refresh to check status."
                }
            } catch { message = error.localizedDescription }
        }
    }
}
