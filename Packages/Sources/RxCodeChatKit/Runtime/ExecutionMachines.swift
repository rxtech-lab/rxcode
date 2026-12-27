import RuntimeProtocol
import RxCodeCore
import SwiftUI

#if os(iOS)
    import RxMobilePairingUI
#endif

public struct ExecutionMachines: View {
    private let directory = RuntimeDirectory.shared
    @State private var selected: ExecutionMachine?
    @State private var adding = false
    let setup: ((@escaping () -> Void) -> AnyView)?
    let terminal: (([String]) -> AnyView)?

    public init(setup: ((@escaping () -> Void) -> AnyView)? = nil, terminal: (([String]) -> AnyView)? = nil) {
        self.setup = setup
        self.terminal = terminal
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(iOS)
                if directory.machines.isEmpty {
                    ContentUnavailableView {
                        Label("Linux runtimes", systemImage: "server.rack")
                    } description: {
                        Text("Pair a server to keep working while your Mac is offline.")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Button {
                        adding = true
                    } label: {
                        Text("Add Runtime").font(.body.weight(.medium)).lineLimit(1).fixedSize()
                    }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 12)
                } else {
                    ForEach(directory.machines) { machine in
                        Button {
                            selected = machine
                        } label: {
                            MachineRow(machine: machine)
                        }
                        .buttonStyle(.plain)
                    }
                    Button("Add Runtime", systemImage: "plus") { adding = true }.buttonStyle(.borderless)
                }
            #else
                HStack {
                    Text("Execution machines").font(.headline)
                    Spacer()
                    Button("Add Runtime", systemImage: "plus", action: { adding = true }).buttonStyle(
                        .borderedProminent)
                }
                GroupBox {
                    VStack(spacing: 12) {
                        #if os(macOS)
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
                        #endif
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
            #endif
        }
        .sensoryFeedback(.selection, trigger: adding)
        .task(id: directory.machines.map(\.id)) {
            while !Task.isCancelled {
                for machine in directory.machines { try? await directory.refresh(machine) }
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .sheet(item: $selected) { machine in
            MachineView(initialMachine: machine, terminal: terminal)
        }
        .sheet(isPresented: $adding) {
            NavigationStack {
                Group {
                    #if os(macOS)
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
                                RuntimePairing { adding = false }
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
                    #else
                        List {
                            NavigationLink {
                                RuntimePairing { adding = false }
                            } label: {
                                Label("Pair Existing Runtime", systemImage: "qrcode")
                            }
                        }
                    #endif
                }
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

/// Retained only while the user is reviewing the invitation.
public struct RuntimePairingLink: Identifiable {
    public let id = UUID()
    fileprivate let link: String

    public init?(_ url: URL) {
        guard url.absoluteString.hasPrefix("https://www.flowcy.dev/pair/runtime#"),
              url.absoluteString.utf8.count < 4096 else { return nil }
        link = url.absoluteString
    }
}

public struct RuntimePairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let invitation: RuntimePairingLink

    public init(_ invitation: RuntimePairingLink) { self.invitation = invitation }
    public var body: some View {
        NavigationStack {
            RuntimePairing(link: invitation.link) { dismiss() }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }.runtimeSize()
    }
}

struct RuntimePairing: View {
    let done: () -> Void
    @State private var link: String

    init(link: String = "", done: @escaping () -> Void) {
        _link = State(initialValue: link)
        self.done = done
    }

    @State private var code: String?
    @State private var error: String?
    @State private var working = false
    @State private var scanning = false
    @State private var attempt: UUID?
    private let directory = RuntimeDirectory.shared

    var body: some View {
        Form {
            Section("Pair with Linux") {
                Text(
                    "On a paired Mac, open the machine and choose Show QR Code, or run rxcode pair in your Linux terminal. Only use an invitation from a machine you trust."
                )
                SecureField("Pairing link", text: $link).disabled(working)
                #if os(iOS)
                    Button("Scan QR Code", systemImage: "qrcode.viewfinder") { scanning = true }
                        .disabled(working)
                        .sheet(isPresented: $scanning) {
                            QRScannerView {
                                link = $0
                                scanning = false
                            }
                        }
                #endif
                if let invitation = try? RuntimeInvitation.parse(link) {
                    Text("Runtime " + String(invitation.runtime.prefix(16))).font(.caption.monospaced())
                    if let host = invitation.direct?.host { LabeledContent("Direct", value: host) }
                    if let host = invitation.relay?.host { LabeledContent("Relay", value: host) }
                }
                Button("Connect") { attempt = UUID() }.disabled(working || link.isEmpty)
            }
            if let code {
                Section("Approve on your Mac or in the terminal only if both codes match") {
                    Text(code).font(.largeTitle.monospacedDigit()).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Pair Existing Runtime")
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
        .sensoryFeedback(.selection, trigger: code)
        .task(id: attempt) {
            guard attempt != nil else { return }
            working = true
            defer {
                working = false
                code = nil
            }
            do {
                let token = try RuntimeInvitation.parse(
                    link.trimmingCharacters(in: .whitespacesAndNewlines))
                let machine = ExecutionMachine(
                    id: token.runtime, direct: token.direct, relay: token.relay, name: "Linux")
                let key = try directory.identity(machine.id)
                let reply = try await directory.request(
                    .join(invitation: token.id, proof: token.proof(for: key.id)), on: machine)
                guard reply.code == token.confirmation(for: key.id) else {
                    throw RuntimeFailure("Confirmation mismatch")
                }
                code = reply.code
                link = ""
                while Date() < token.expires {
                    try await Task.sleep(for: .seconds(2))
                    if (try? await directory.refresh(machine)) != nil {
                        done()
                        return
                    }
                }
                throw RuntimeFailure("The invitation expired")
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

public struct RuntimeDestinationPicker: View {
    let directory = RuntimeDirectory.shared
    let agent: AgentProfile?
    let config: TaskAgentConfig?
    let project: Project?
    let task: ProjectTask?
    @State private var selected: ExecutionMachine?
    public init(
        agent: AgentProfile? = nil, config: TaskAgentConfig? = nil, project: Project? = nil, task: ProjectTask? = nil
    ) {
        self.agent = agent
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
                }
            } label: {
                Label("Run on", systemImage: "desktopcomputer")
            }
            .sheet(item: $selected) { machine in
                MachineView(initialMachine: machine, profile: agent, config: config, project: project, task: task)
            }
        }
    }
}

struct RuntimeMaintenance: View {
    let machine: ExecutionMachine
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
