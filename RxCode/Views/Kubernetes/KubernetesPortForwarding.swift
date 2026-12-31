import RxCodeCore
import SwiftUI

struct KubernetesPortForwarding: View {
    @Environment(KubernetesModel.self) private var model
    @State private var adding = false
    @State private var stopping: KubeForward?

    var body: some View {
        let forwards = model.forwards
        let routes = forwards.routes.filter { model.namespace == nil || model.namespace == $0.namespace }
        VStack(spacing: 0) {
            HStack {
                Label("Local connections", systemImage: "network").font(.headline)
                Spacer()
                Button("Forward Port…", systemImage: "plus") { adding = true }
                    .disabled(model.context == nil || model.isRemote)
            }.padding(14)
            Divider()

            if model.isRemote {
                ContentUnavailableView(
                    "Local Port Forwarding Unavailable",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("Port forwarding runs kubectl locally on this Mac. Use Private Previews or an SSH tunnel to reach services on \(model.targetName).")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if routes.isEmpty {
                ContentUnavailableView("No Port Forwards", systemImage: "arrow.left.arrow.right",
                    description: Text("Forward a port from a pod or service to this Mac. Connections stop when you switch contexts or close this window."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(routes) {
                    TableColumn("Local address") { route in
                        HStack(spacing: 7) {
                            Circle().fill(route.ready ? ClaudeTheme.statusSuccess : ClaudeTheme.statusWarning)
                                .frame(width: 8, height: 8).help(route.ready ? "Listening" : "Connecting")
                            Text(route.address).monospacedDigit().textSelection(.enabled)
                        }
                    }.width(min: 146, ideal: 170, max: 200)
                    TableColumn("Namespace", value: \.namespace)
                    TableColumn("Remote target") { route in
                        Text("\(route.target):\(route.remote)").lineLimit(1)
                            .help("\(route.context) · \(route.target):\(route.remote)")
                    }
                    TableColumn("Status") { route in Text(route.ready ? "Listening" : "Connecting") }
                        .width(90)
                    TableColumn("") { route in
                        Button("Stop") { stopping = route }.buttonStyle(.bordered)
                    }.width(70)
                }.scrollContentBackground(.hidden)
            }
        }
        .background(ClaudeTheme.background)
        .appThemeForeground()
        .sheet(isPresented: $adding) {
            if let context = model.context {
                KubeForwardSheet(context: context)
            }
        }
        .onChange(of: model.context) { adding = false }
        .confirmationDialog("Stop port forwarding?", isPresented: Binding(
            get: { stopping != nil }, set: { if !$0 { stopping = nil } }
        ), titleVisibility: .visible, presenting: stopping) { route in
            Button("Stop Forwarding", role: .destructive) {
                forwards.stop(route.id)
                model.notice = "Stopped forwarding \(route.address)"
            }
        } message: { route in
            Text("Connections to \(route.address) will close.")
        }
        .alert("Port Forwarding Stopped", isPresented: Binding(
            get: { forwards.error != nil }, set: { if !$0 { forwards.error = nil } }
        )) { Button("OK") {} } message: { Text(forwards.error ?? "") }
    }
}

struct KubeForwardSheet: View {
    @Environment(KubernetesModel.self) private var model
    let context: String
    @State private var kind: KubeKind
    @State private var namespace: String
    @State private var targetID: String
    @State private var local = ""
    @State private var remote = ""

    init(context: String, initial: KubeResource? = nil) {
        self.context = context
        _kind = State(initialValue: initial?.kind ?? .services)
        _namespace = State(initialValue: initial?.namespace ?? "")
        _targetID = State(initialValue: initial?.id ?? "")
    }

    private var items: [KubeResource] {
        (model.resources[kind] ?? []).filter { $0.namespace != nil && $0.status != "Terminating" }
    }

    private var target: KubeResource? {
        items.first { $0.namespace == namespace && $0.id == targetID }
    }

    private var route: KubeForward? {
        guard let target, let local = Int(local), let remote = Int(remote), model.context == context else { return nil }
        return try? KubeForward(context: context, item: target, local: local, remote: remote)
    }

    var body: some View {
        let namespaces = Set(items.compactMap(\.namespace)).sorted()
        let targets = items.filter { $0.namespace == namespace }.sorted { $0.name < $1.name }
        let occupied = model.forwards.routes.contains { $0.local == Int(local) }
        KubernetesSetupSheet(
            title: "Forward Port", button: "Start Forwarding", enabled: route != nil && !occupied,
            progress: "Starting port forward…", success: "Requested forwarding on 127.0.0.1:\(local)",
            submit: {
                guard let route else { throw CancellationError() }
                try model.forwards.start(route)
            }
        ) {
            Section {
                LabeledContent("Context", value: context)
                Picker("Target", selection: $kind) {
                    Text("Service").tag(KubeKind.services)
                    Text("Pod").tag(KubeKind.pods)
                }.pickerStyle(.segmented)
                Picker("Namespace", selection: $namespace) {
                    Text("Choose a namespace").tag("")
                    ForEach(namespaces, id: \.self) { Text($0).tag($0) }
                }
                Picker("Name", selection: $targetID) {
                    Text("Choose a target").tag("")
                    ForEach(targets) { item in Text(item.name).tag(item.id) }
                }.disabled(namespace.isEmpty)
            } footer: {
                if let failure = model.failures[kind] {
                    Text(failure).foregroundStyle(ClaudeTheme.statusWarning)
                } else if items.isEmpty {
                    Text("No available \(kind.title.lowercased()) in the current selection.")
                } else if kind == .services, let target {
                    Text(target.detail)
                }
            }
            Section {
                TextField("Local port", text: $local, prompt: Text("8080"))
                TextField("Remote port", text: $remote, prompt: Text("80"))
            } footer: {
                if occupied {
                    Text("Another forward already uses this local port.").foregroundStyle(ClaudeTheme.statusWarning)
                } else {
                    Text("TCP ports must be between 1 and 65535. Only this Mac can connect at 127.0.0.1.")
                }
            }
        }
        .onChange(of: namespaces, initial: true) {
            if !namespaces.contains(namespace) {
                namespace = namespaces.count == 1 ? namespaces[0] : ""
            }
        }
        .onChange(of: targets.map(\.id)) {
            if target == nil { targetID = "" }
        }
    }
}
