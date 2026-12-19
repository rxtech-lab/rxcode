import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

/// Setup operations stay in the sheet until the CLI has accepted them.
struct KubernetesSetupSheet<Content: View>: View {
    @Environment(KubernetesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let title: String
    let button: String
    let enabled: Bool
    let progress: String
    let success: String
    var confirmation: String?
    let submit: () async throws -> Void
    @ViewBuilder let content: () -> Content
    @State private var running = false
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form { content() }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeTheme.background)
                .navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(button) {
                            if confirmation == nil { perform() }
                            else { confirming = true }
                        }
                        .disabled(!enabled || model.busy)
                        .confirmationDialog("\(title)?", isPresented: $confirming, titleVisibility: .visible) {
                            Button(button) { perform() }
                            Button("Cancel", role: .cancel) {}
                        } message: { Text(verbatim: confirmation ?? "") }
                    }
                }
        }
        .appThemeForeground()
        .disabled(running)
        .interactiveDismissDisabled(running)
        .frame(width: 530, height: 425)
        .overlay {
            if running {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }
                .padding().glassEffect()
            }
        }
        .alert("\(title) Failed", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) { Button("OK") {} } message: { Text(error ?? "") }
    }

    private func perform() {
        guard enabled, !running, !model.busy else { return }
        running = true
        Task {
            defer { running = false }
            do {
                try await submit()
                await model.refresh()
                model.notice = success
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct KubernetesAddClusterSheet: View {
    @Environment(KubernetesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var file: URL?
    @State private var request = UUID()
    @State private var preview: KubeConfigFiles.Preview?
    @State private var selected = ""
    @State private var error: String?
    @State private var unlinking: String?

    var body: some View {
        KubernetesSetupSheet(
            title: "Add Cluster", button: "Add and Connect", enabled: preview?.contexts.contains(selected) == true,
            progress: "Adding cluster…", success: "Added kubeconfig for \(selected)",
            submit: {
                guard let preview else { throw CancellationError() }
                try await KubeConfigFiles.link(preview, selecting: selected)
            }
        ) {
            Section {
                LabeledContent("Kubeconfig") {
                    if let file {
                        Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle).help(file.path)
                    }
                    Button("Choose File…") { choosing = true }
                }
                if let preview {
                    Picker("Connect to", selection: $selected) {
                        ForEach(preview.contexts, id: \.self) { Text($0).tag($0) }
                    }
                } else if let error {
                    Text(error).foregroundStyle(ClaudeTheme.statusError)
                } else if file != nil {
                    ProgressView("Reading contexts…").controlSize(.small)
                }
            } footer: {
                Text("Only link files you trust. Kubeconfigs can run local authentication programs. RxCode keeps the file in place, adds all its contexts and remembers the selection separately from your terminal.")
            }
            if !KubeConfigFiles.paths.isEmpty {
                Section("Linked Kubeconfigs") {
                    ForEach(KubeConfigFiles.paths, id: \.self) { path in
                        LabeledContent {
                            Button("Unlink…", role: .destructive) { unlinking = path }
                        } label: {
                            Text(path).truncationMode(.middle).lineLimit(1).help(path)
                        }
                    }
                }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            preview = nil
            error = nil
            do {
                file = try result.get()
                request = UUID()
            } catch { self.error = error.localizedDescription }
        }
        .task(id: request) {
            guard let file else { return }
            do {
                let value = try await KubeConfigFiles.preview(file)
                guard !Task.isCancelled else { return }
                preview = value
                selected = value.contexts.first ?? ""
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .confirmationDialog("Unlink this kubeconfig?", isPresented: Binding(
            get: { unlinking != nil }, set: { if !$0 { unlinking = nil } }
        ), presenting: unlinking) { path in
            Button("Unlink", role: .destructive) {
                KubeConfigFiles.unlink(path)
                dismiss()
                Task {
                    await model.refresh()
                    model.notice = "Kubeconfig unlinked"
                }
            }
        } message: { path in
            Text("RxCode will stop using \(path). The file and clusters will remain unchanged.")
        }
    }
}

struct HelmPluginSheet: View {
    let helm: Helm
    @State private var source = ""
    @State private var version = ""

    var body: some View {
        KubernetesSetupSheet(
            title: "Install Helm Plugin", button: "Install Plugin",
            enabled: Helm.validPlugin(source: source, version: version),
            progress: "Installing plugin…", success: "Installed Helm plugin",
            confirmation: "This plugin can run code on your Mac during installation and use. Install only if you trust this source.\n\n\(source)\nVersion \(version.isEmpty ? "latest" : version)",
            submit: { try await helm.installPlugin(source: source, version: version) }
        ) {
            Section {
                TextField("Plugin URL", text: $source, prompt: Text("https://github.com/owner/plugin"))
                TextField("Version", text: $version, prompt: Text("Latest"))
            } footer: {
                Text("Enter an HTTPS repository or archive URL without credentials, query parameters or fragments. Use a version such as v1.2.3 to pin the plugin. Helm uses its default signature checks.")
            }
            Section("Review Source") {
                if !source.isEmpty {
                    Text(verbatim: source).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Label("Helm plugins run locally and may access your files and credentials. Verify the source before installing.",
                      systemImage: "exclamationmark.shield")
                    .foregroundStyle(ClaudeTheme.statusWarning)
            }
        }
    }
}

struct HelmAddRepositorySheet: View {
    let helm: Helm
    @State private var name = ""
    @State private var url = ""

    var body: some View {
        KubernetesSetupSheet(
            title: "Add Helm Repository", button: "Add Repository",
            enabled: Helm.validRepository(name: name, url: url),
            progress: "Downloading repository index…", success: "Added \(name)",
            submit: { try await helm.addRepository(name: name, url: url) }
        ) {
            Section {
                TextField("Name", text: $name, prompt: Text("prometheus-community"))
                TextField("Repository URL", text: $url, prompt: Text("https://prometheus-community.github.io/helm-charts"))
            } footer: {
                Text("Use a unique name and an HTTPS address without credentials, query parameters or fragments. Helm saves the repository on this Mac and downloads its chart index.")
            }
        }
    }
}

struct HelmInstallSheet: View {
    @Environment(KubernetesModel.self) private var model
    let helm: Helm
    let chart: Helm.Chart
    let context: String
    @State var namespace: String
    @State private var release = ""
    @State private var createNamespace = false
    @State private var choosing = false
    @State private var values: URL?
    @State private var repository: Helm.Repository?
    @State private var repositoryError: String?

    var body: some View {
        KubernetesSetupSheet(
            title: "Install Helm Chart", button: "Install",
            enabled: repository != nil && Helm.validRelease(release) && Helm.validNamespace(namespace) && model.context == context,
            progress: "Installing \(release)…", success: "Installed \(release) in \(namespace)",
            submit: {
                guard let repository else { throw CancellationError() }
                try await helm.install(chart: chart, release: release, context: context, namespace: namespace,
                                       createNamespace: createNamespace, values: values, repository: repository)
            }
        ) {
            Section {
                LabeledContent("Chart", value: "\(chart.name) · \(chart.version)")
                if let repository {
                    LabeledContent("Repository", value: repository.displayURL).textSelection(.enabled)
                } else if let repositoryError {
                    Text(repositoryError).foregroundStyle(ClaudeTheme.statusError)
                } else {
                    ProgressView("Checking repository…").controlSize(.small)
                }
                LabeledContent("Context", value: context)
                if model.context != context {
                    Text("The selected context changed. Reopen this chart to continue.")
                        .foregroundStyle(ClaudeTheme.statusWarning)
                }
            }
            Section {
                TextField("Release name", text: $release, prompt: Text("my-release"))
                TextField("Namespace", text: $namespace)
                Toggle("Create namespace if missing", isOn: $createNamespace)
                LabeledContent("Values") {
                    if let values {
                        Text(values.lastPathComponent).lineLimit(1).help(values.path)
                        Button("Clear") { self.values = nil }
                    } else {
                        Button("Choose YAML…") { choosing = true }
                    }
                }
            } footer: {
                if !release.isEmpty && !Helm.validRelease(release) {
                    Text("Use at most 53 lowercase letters, digits, dots or hyphens. Start and end each part with a letter or digit.")
                } else if !Helm.validNamespace(namespace) {
                    Text("Enter a namespace of up to 63 lowercase letters, digits or hyphens.")
                } else {
                    Text("Install only trusted charts. They can create cluster-wide resources and run workloads.")
                }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.yaml, .json]) { result in
            if case .success(let file) = result { values = file }
        }
        .task {
            do {
                repository = try await helm.repository(for: chart)
            } catch {
                if !Task.isCancelled { repositoryError = error.localizedDescription }
            }
        }
        .onAppear {
            let suggested = String(chart.name.split(separator: "/").last ?? "")
            if release.isEmpty, Helm.validRelease(suggested) { release = suggested }
        }
    }
}
