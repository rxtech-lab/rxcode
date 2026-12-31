import RuntimeProtocol
import RxCodeCore
import SwiftUI

struct ContainerSystemView: View {
    @Environment(ContainersModel.self) private var model
    @State private var restart = false

    var body: some View {
        let status = model.status
        let running = status?.running == true
        VStack(spacing: 0) {
            if model.isRemote {
                ContainerHeading(icon: "server.rack", title: "Docker · \(model.targetName)",
                                 subtitle: model.target.route ?? "Remote runtime") {
                    ContainerBadge(text: status?.status.capitalized ?? "Unavailable",
                                   color: running ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                        .disabled(model.loading)
                }
                ClaudeThemeDivider()
                Form {
                    Section("Docker Engine") {
                        LabeledContent("Runtime", value: model.targetName)
                        LabeledContent("Route", value: model.target.route ?? "Offline")
                        LabeledContent("CLI version", value: status?.client?.version ?? "Unavailable")
                        LabeledContent("Server version", value: status?.server?.version ?? "Offline")
                        if let error = model.runtimeError ?? model.remoteDockerStatus?.error {
                            Text(error).foregroundStyle(ClaudeTheme.textSecondary)
                        }
                    }
                    if let host = status?.host {
                        Section("Host") {
                            LabeledContent("Operating system", value: host.operatingSystem)
                            LabeledContent("Architecture", value: host.architecture)
                            LabeledContent("CPUs", value: String(host.cpus))
                            if let memory = model.remoteDockerStatus?.memoryBytes {
                                LabeledContent("Memory", value: containerBytes(memory))
                            }
                        }
                    }
                }.formStyle(.grouped)
            } else {
                ContainerHeading(icon: "cpu", title: "Apple container", subtitle: AppleContainerRuntime.executable) {
                    ContainerBadge(text: status?.status.capitalized ?? "Unavailable", color: running ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
                    if running {
                        Button("Restart…", systemImage: "arrow.clockwise") { restart = true }
                    } else if status != nil {
                        Button("Start", systemImage: "play.fill") {
                            model.systemAction("Start Runtime") { try await model.system.start(restart: false) }
                        }.buttonStyle(.borderedProminent)
                    }
                }
                ClaudeThemeDivider()
                Form {
                    Section("Runtime") {
                        LabeledContent("CLI version", value: status?.client?.version ?? "Unavailable")
                        LabeledContent("Server version", value: status?.server?.version ?? "Offline")
                        if let error = model.runtimeError { Text(error).foregroundStyle(ClaudeTheme.textSecondary) }
                        HStack {
                            if FileManager.default.isExecutableFile(atPath: ContainerSystem.updater) {
                                Button("Update Runtime…", systemImage: "arrow.down.circle") { model.sheet = .update }
                                    .disabled(model.loading)
                            }
                            Link("Releases and installers", destination: URL(string: "https://github.com/apple/container/releases/latest")!)
                        }
                    }
                    if let host = status?.host {
                        Section("Host") {
                            LabeledContent("macOS", value: host.operatingSystem)
                            LabeledContent("Architecture", value: host.architecture)
                            LabeledContent("CPUs", value: String(host.cpus))
                        }
                    }
                }.formStyle(.grouped)
            }
        }
        .confirmationDialog("Restart Apple container?", isPresented: $restart, titleVisibility: .visible) {
            Button("Restart Runtime", role: .destructive) {
                model.systemAction("Restart Runtime") { try await model.system.start(restart: true) }
            }
        } message: {
            Text("This interrupts all running containers. You may need to start them again manually.")
        }
    }
}

struct ContainerUpdateSheet: View {
    @Environment(ContainersModel.self) private var model
    @State private var confirm = false
    @State private var installing = false
    @State private var process = TerminalProcess()
    @State private var restore = false
    @State private var phase = ""

    var body: some View {
        VStack(spacing: 0) {
            ContainerHeading(icon: "arrow.down.circle", title: "Apple container",
                             subtitle: "Installed version " + (model.status?.client?.version ?? "unknown")) {
                if !model.updating {
                    Button("Update…") { confirm = true }.buttonStyle(.borderedProminent)
                }
            }
            ClaudeThemeDivider()
            if installing {
                EmbeddedTerminalView(executable: ContainerSystem.updater, arguments: [],
                                     environment: ["PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TERM=xterm-256color"],
                                     onProcessTerminated: { code in
                    Task { @MainActor in await finish(code) }
                }, process: process)
            } else {
                Form {
                    Section("Latest release") {
                        Text("Apple’s updater checks for the latest release and may ask for your Mac administrator password in the terminal. Decline any unsigned package.")
                        Link("Review release notes", destination: URL(string: "https://github.com/apple/container/releases/latest")!)
                    }
                    Section("Downtime") {
                        Text("Updating stops the runtime and interrupts all containers. Flowcy starts the runtime again if it was running. You may need to restart individual containers.")
                    }
                }.formStyle(.grouped)
            }
        }
        .overlay { if !phase.isEmpty { ProgressView(phase).padding().glassEffect() } }
        .confirmationDialog("Stop services and run Apple’s updater?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Update Runtime", role: .destructive) {
                model.updating = true
                phase = "Preparing runtime…"
                Task {
                    do {
                        restore = await model.system.status()?.running == true
                        if restore { try await model.system.stop() }
                        phase = ""
                        installing = true
                    } catch {
                        model.updating = false
                        model.sheet = nil
                        model.failure = error.localizedDescription
                    }
                }
            }
        }
    }

    private func finish(_ code: Int32) async {
        phase = "Refreshing runtime…"
        let oldVersion = model.status?.client?.version
        var failure: String?
        if code != 0 { failure = "Apple’s updater exited with status \(code)." }
        if restore {
            do { try await model.system.start(restart: false) }
            catch { failure = "The runtime could not restart. Check its status and start it again." }
        }
        await model.refresh()
        model.updating = false
        model.sheet = nil
        if let failure { model.failure = failure }
        else if let version = model.status?.client?.version {
            model.notice = version == oldVersion ? "Runtime unchanged · \(version)" : "Updated to \(version)"
        } else { model.failure = "Could not verify the installed runtime version." }
    }
}
