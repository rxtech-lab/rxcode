import JSONSchema
import JSONSchemaForm
import RxCodeCore
import RxCodeEditor
import SwiftUI

/// Sheet sizes shared by the chart detail and install views.
enum HelmSheetSize {
    static func apply<V: View>(_ view: V) -> some View {
        view.frame(minWidth: 860, idealWidth: 980, maxWidth: .infinity,
                   minHeight: 700, idealHeight: 880, maxHeight: .infinity)
    }
}

/// The install sheet when it opens straight from the chart list.
struct HelmInstallSheet: View {
    let helm: Helm
    let chart: Helm.Chart
    let context: String
    let namespace: String
    let close: () -> Void

    var body: some View {
        HelmSheetSize.apply(NavigationStack {
            HelmInstallView(helm: helm, chart: chart, context: context, namespace: namespace, close: close)
        })
    }
}

/// Install a chart: pick its version and namespace, edit values.yaml, and
/// optionally let an agent build and fill a form that writes into the YAML.
/// Everything entered is kept as a draft until the chart is installed.
struct HelmInstallView: View {
    @Environment(KubernetesModel.self) private var model
    @Environment(AppState.self) private var appState

    let helm: Helm
    /// The chart as listed; `version` picks the one to install.
    let chart: Helm.Chart
    let context: String
    let close: () -> Void
    private let initialNamespace: String
    private let initialVersion: String

    private enum Tab: String, CaseIterable, Identifiable {
        case yaml = "Values YAML"
        case form = "Form"
        var id: Self { self }
    }

    @State private var versions: [Helm.Chart] = []
    @State private var version: String
    @State private var namespace: String
    @State private var namespaces: [String] = []
    @State private var release: String
    @State private var createNamespace: Bool
    @State private var repository: Helm.Repository?
    @State private var repositoryError: String?

    @State private var yaml: String
    @State private var hasYAML: Bool
    @State private var defaults: String?
    @State private var replaceYAMLOnLoad = false
    @State private var loadingValues = false
    @State private var valuesError: String?
    @State private var pendingVersion: String?
    @State private var readmes: [String: String] = [:]

    @State private var tab = Tab.yaml
    @State private var form: HelmValuesForm?
    @State private var schema: JSONSchema?
    @State private var formData: FormData
    @State private var aiModel: GeneralAIModel = .taskAgent
    @State private var showsGenerate = false
    @State private var showsAutoFill = false
    @State private var instructions = ""
    @State private var generating = false
    @State private var autoFilling = false
    @State private var aiError: String?

    @State private var restoredDraft: Bool
    @State private var saveTask: Task<Void, Never>?
    @State private var finished = false
    @State private var confirmingDiscard = false
    @State private var confirmingInstall = false
    @State private var installing = false
    @State private var error: String?
    @State private var status: String?

    init(helm: Helm, chart: Helm.Chart, context: String, namespace: String, version: String? = nil, close: @escaping () -> Void) {
        self.helm = helm
        self.chart = chart
        self.context = context
        self.close = close
        initialNamespace = namespace
        initialVersion = version ?? chart.version
        let draft = HelmInstallDraft.load(chart: chart.name, context: context)
        let suggested = Helm.validRelease(chart.shortName) ? chart.shortName : ""
        _version = State(initialValue: version ?? draft?.version ?? chart.version)
        _namespace = State(initialValue: draft?.namespace ?? namespace)
        _release = State(initialValue: draft?.release ?? suggested)
        _createNamespace = State(initialValue: draft?.createNamespace ?? false)
        _yaml = State(initialValue: draft?.yaml ?? "")
        _hasYAML = State(initialValue: draft?.yaml != nil)
        let form = draft?.form
        _form = State(initialValue: form)
        _schema = State(initialValue: form.flatMap { try? JSONSchema(jsonString: $0.schema) })
        _formData = State(initialValue: draft?.formValues.flatMap { try? FormData.fromJSONString($0) } ?? .object(properties: [:]))
        _restoredDraft = State(initialValue: draft != nil)
    }

    private var selectedChart: Helm.Chart {
        chart.with(version: version, appVersion: versions.first { $0.version == version }?.appVersion)
    }

    private var yamlModified: Bool { hasYAML && yaml != defaults }

    private var canInstall: Bool {
        repository != nil && hasYAML && !loadingValues && Helm.validRelease(release) && Helm.validNamespace(namespace)
            && model.context == context && !installing
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            summary
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeTheme.background)
        .appThemeForeground()
        .navigationTitle("Install \(chart.name)")
        .toolbar { toolbar }
        .disabled(installing || generating || autoFilling)
        .overlay {
            if installing {
                PetActionStatusOverlay(message: "Installing \(release)…")
            } else if generating {
                PetActionStatusOverlay(message: "Generating form…")
            } else if autoFilling {
                PetActionStatusOverlay(message: "Filling values…")
            }
        }
        .overlay(alignment: .bottom) {
            if let status {
                Label(status, systemImage: "checkmark.circle.fill")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect()
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task {
                        try? await Task.sleep(for: .seconds(3))
                        withAnimation { self.status = nil }
                    }
            }
        }
        .alert("Values Form", isPresented: Binding(get: { aiError != nil }, set: { if !$0 { aiError = nil } })) {
            Button("OK") {}
        } message: { Text(aiError ?? "") }
        .alert("Install Failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
        .confirmationDialog("Replace your YAML?", isPresented: Binding(
            get: { pendingVersion != nil }, set: { if !$0 { pendingVersion = nil } }
        ), titleVisibility: .visible, presenting: pendingVersion) { next in
            Button("Use \(next) Defaults", role: .destructive) {
                replaceYAMLOnLoad = true
                version = next
            }
            Button("Keep My YAML") { version = next }
            Button("Cancel", role: .cancel) {}
        } message: { next in
            Text("You edited the values for \(version). Version \(next) can have different defaults.")
        }
        .confirmationDialog("Discard this draft?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard Draft", role: .destructive) { discardDraft() }
        } message: {
            Text("Your YAML edits, form and entered values for \(chart.name) will be removed.")
        }
        .confirmationDialog("Install \(release)?", isPresented: $confirmingInstall, titleVisibility: .visible) {
            Button("Install") { install() }
        } message: {
            Text("Installs \(chart.name) \(version) into namespace \(namespace) on \(context). Charts can create cluster-wide resources and run workloads.")
        }
        .task { await setUp() }
        .task(id: version) { await loadValues() }
        .onChange(of: draft) { scheduleSave() }
        .onChange(of: formData) { syncFormToYAML() }
        .onChange(of: tab) { if tab == .form { seedForm() } }
        .onChange(of: namespace) { suggestCreateNamespace() }
        .onDisappear { saveNow() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Version")
                Picker("Version", selection: Binding(get: { version }, set: { changeVersion(to: $0) })) {
                    if !versions.contains(where: { $0.version == version }) { Text(version).tag(version) }
                    ForEach(versions, id: \.version) { item in
                        Text(item.appVersion.map { "\(item.version)  ·  app \($0)" } ?? item.version).tag(item.version)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Namespace")
                HStack(spacing: 2) {
                    TextField("Namespace", text: $namespace)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                    Menu {
                        ForEach(namespaces, id: \.self) { name in
                            Button(name) { namespace = name }
                        }
                    } label: { Image(systemName: "chevron.down") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(namespaces.isEmpty)
                    .help("Choose an existing namespace")
                }
            }
            Toggle("Create if missing", isOn: $createNamespace)
                .fixedSize()
                .padding(.bottom, 4)
            VStack(alignment: .leading, spacing: 5) {
                Text("Release")
                TextField("Release name", text: $release, prompt: Text("my-release"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var summary: some View {
        HStack(spacing: 10) {
            Group {
                if let repositoryError {
                    Label(repositoryError, systemImage: "exclamationmark.triangle").foregroundStyle(ClaudeTheme.statusError)
                } else if !release.isEmpty && !Helm.validRelease(release) {
                    Label("Release names use up to 53 lowercase letters, digits, dots or hyphens.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(ClaudeTheme.statusWarning)
                } else if !Helm.validNamespace(namespace) {
                    Label("Namespaces use up to 63 lowercase letters, digits or hyphens.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(ClaudeTheme.statusWarning)
                } else if model.context != context {
                    Label("The selected context changed. Reopen this chart to continue.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(ClaudeTheme.statusWarning)
                } else {
                    Label("\(context) / \(namespace)", systemImage: "server.rack")
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .help("Deploying **\(chart.shortName)** \(version) from the **\(chart.repositoryName)** repository into namespace **\(namespace)** on **\(context)**")
                }
            }
            .font(.callout)
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 8)
            if restoredDraft {
                Label("Draft restored", systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .help("Your entries from last time were restored. Discard the draft from the More menu.")
            }
            if tab == .yaml || form != nil {
                generateButton.fixedSize()
            }
            if form != nil {
                Button("Auto-fill", systemImage: "wand.and.stars") { showsAutoFill = true }
                    .fixedSize()
                    .disabled(loadingValues || !hasYAML)
                    .popover(isPresented: $showsAutoFill) { autoFillPopover }
            }
            Picker("View", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            moreMenu
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Content

    @ViewBuilder private var content: some View {
        switch tab {
        case .yaml: yamlEditor
        case .form: formContent
        }
    }

    @ViewBuilder private var yamlEditor: some View {
        if !hasYAML, let valuesError {
            ContentUnavailableView {
                Label("Values Unavailable", systemImage: "exclamationmark.triangle")
            } description: { Text(valuesError) } actions: {
                Button("Retry") { Task { await loadValues() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !hasYAML {
            ProgressView("Loading values for \(version)…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            CodeEditorView(text: $yaml, language: "yaml", fontSize: ClaudeTheme.size(12))
                .overlay(alignment: .topTrailing) {
                    if loadingValues {
                        ProgressView().controlSize(.small).padding(10)
                    }
                }
        }
    }

    @ViewBuilder private var formContent: some View {
        if let schema, let form {
            Form {
                Section {
                    JSONSchemaForm(schema: schema, uiSchema: nil, formData: $formData, schemaJSON: form.schema,
                                   liveValidate: true, showSubmitButton: false)
                        .id(form.schema)
                } header: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let text = form.summary, !text.isEmpty { Text(text) }
                        Text("Generated by \(form.generatedBy) for version \(form.chartVersion)")
                            .font(.caption)
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                    .textCase(nil)
                } footer: {
                    let extra = overrides().count
                    Text(extra == 0
                         ? "Changes are written into the values YAML."
                         : "Changes are written into the values YAML. \(extra) value(s) not in the YAML are passed to Helm as overrides.")
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        } else {
            ContentUnavailableView {
                Label("No Values Form", systemImage: "list.bullet.rectangle")
            } description: {
                Text("An agent can read this chart's values.yaml and README and build a form for the settings you should review.")
            } actions: {
                generateButton.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Close") { close() }
                .help("Close. Your entries are kept as a draft.")
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Install") { confirmingInstall = true }
                .disabled(!canInstall)
        }
    }

    private var moreMenu: some View {
        Menu("More", systemImage: "ellipsis.circle") {
            Button("Reset YAML to \(version) Defaults") {
                if let defaults { yaml = defaults }
            }
            .disabled(defaults == nil || !yamlModified)
            Button("Remove Form") {
                form = nil
                schema = nil
                formData = .object(properties: [:])
            }
            .disabled(form == nil)
            Divider()
            Button("Discard Draft…", role: .destructive) { confirmingDiscard = true }
        }
        .labelStyle(.iconOnly)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var generateButton: some View {
        Button(form == nil ? "Generate Form…" : "Regenerate Form", systemImage: "sparkles") {
            showsGenerate = true
        }
        .help("Let an agent build a form from this chart's values")
        .disabled(!hasYAML || loadingValues)
        .popover(isPresented: $showsGenerate) { generatePopover }
    }

    private var generatePopover: some View {
        aiPopover(
            title: form == nil ? "Generate a Values Form" : "Regenerate the Values Form",
            message: "The agent reads this chart's values.yaml and README and picks the settings you should review, such as credentials, hosts, storage and replicas.",
            action: form == nil ? "Generate" : "Regenerate"
        ) {
            EmptyView()
        } run: {
            await generateForm()
        }
    }

    private var autoFillPopover: some View {
        aiPopover(
            title: "Auto-fill Values",
            message: "The agent fills the form for this release and namespace. Empty secrets are generated on this Mac. You can change any value afterwards.",
            action: "Auto-fill"
        ) {
            TextField("Optional: e.g. expose on airflow.example.com, 3 workers", text: $instructions, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
        } run: {
            await autoFill()
        }
    }

    private func aiPopover<Extra: View>(title: String, message: String, action: String,
                                        @ViewBuilder extra: () -> Extra, run: @escaping () async -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(ClaudeTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            extra()
            LabeledContent("AI model") {
                SuggestionAgentMenu(agent: $aiModel, persistsSelection: false)
            }
            HStack {
                Spacer()
                Button("Cancel") {
                    showsGenerate = false
                    showsAutoFill = false
                }
                Button(action, systemImage: "sparkles") {
                    showsGenerate = false
                    showsAutoFill = false
                    Task { await run() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    // MARK: - Loading

    private func setUp() async {
        aiModel = appState.generalAIModel()
        let helm = helm, chart = chart, client = model.client, context = context
        async let listed = try? helm.versions(of: chart)
        async let repo = Self.repository(helm: helm, chart: chart)
        async let names = try? client.list(.namespaces, context: context, namespace: nil).map(\.name)
        let (found, repoResult, namespaceNames) = await (listed, repo, names)
        guard !Task.isCancelled else { return }
        versions = found ?? []
        switch repoResult {
        case .success(let value): repository = value
        case .failure(let failure): repositoryError = failure.localizedDescription
        }
        namespaces = (namespaceNames ?? model.resources[.namespaces]?.map(\.name) ?? []).sorted()
        suggestCreateNamespace()
    }

    private static func repository(helm: Helm, chart: Helm.Chart) async -> Result<Helm.Repository, Error> {
        do { return .success(try await helm.repository(for: chart)) } catch { return .failure(error) }
    }

    private func loadValues() async {
        let target = version
        loadingValues = true
        valuesError = nil
        defer { if version == target { loadingValues = false } }
        do {
            let text = try await helm.show(.values, chart: chart.with(version: target, appVersion: nil))
            guard !Task.isCancelled, version == target else { return }
            let keep = hasYAML && !replaceYAMLOnLoad && yaml != defaults
            defaults = text
            if !keep { yaml = text }
            hasYAML = true
            replaceYAMLOnLoad = false
        } catch {
            if !Task.isCancelled { valuesError = error.localizedDescription }
        }
    }

    private func changeVersion(to next: String) {
        guard next != version else { return }
        if yamlModified, defaults != nil { pendingVersion = next } else { version = next }
    }

    private func suggestCreateNamespace() {
        guard !namespaces.isEmpty, Helm.validNamespace(namespace) else { return }
        createNamespace = !namespaces.contains(namespace)
    }

    // MARK: - Form ↔ YAML

    private func formLeaves() -> [[String]: JSONValue] {
        guard let data = try? JSONEncoder().encode(formData),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [:] }
        return HelmValuesYAML.flatten(value)
    }

    /// Form values coerced to their field types, limited to the form's fields.
    private func typedFormValues() -> [[String]: JSONValue] {
        guard let form else { return [:] }
        let leaves = formLeaves()
        var result: [[String]: JSONValue] = [:]
        for field in form.fields {
            if let value = leaves[field.path], let typed = HelmValuesForm.coerce(value, to: field.type) {
                result[field.path] = typed
            }
        }
        return result
    }

    private func setForm(_ leaves: [[String]: JSONValue]) {
        let json = HelmValuesYAML.format(HelmValuesYAML.nest(leaves))
        if let value = try? FormData.fromJSONString(json), value != formData { formData = value }
    }

    /// Loads the YAML's current values into the form.
    private func seedForm() {
        guard let form else { return }
        var leaves = formLeaves()
        let fromYAML = HelmValuesYAML.values(at: form.fields.map(\.path), in: yaml)
        for field in form.fields {
            if let value = fromYAML[field.path], let typed = HelmValuesForm.coerce(value, to: field.type) {
                leaves[field.path] = typed
            }
        }
        setForm(leaves)
    }

    private func syncFormToYAML() {
        guard tab == .form, form != nil, hasYAML else { return }
        let updated = HelmValuesYAML.apply(typedFormValues(), to: yaml).yaml
        if updated != yaml { yaml = updated }
    }

    /// Form values the YAML has no line for, minus unchanged defaults.
    private func overrides() -> [[String]: JSONValue] {
        guard let form else { return [:] }
        let missing = HelmValuesYAML.apply(typedFormValues(), to: yaml).missing
        return missing.filter { path, value in
            if value == .string("") { return false }
            guard let field = form.fields.first(where: { $0.path == path }) else { return false }
            return field.defaultValue.flatMap { HelmValuesForm.coerce($0, to: field.type) } != value
        }
    }

    // MARK: - Agent

    private func generateForm() async {
        guard !generating, hasYAML else { return }
        generating = true
        aiError = nil
        defer { generating = false }
        let target = selectedChart
        do {
            var readme = readmes[target.version]
            if readme == nil {
                readme = try? await helm.show(.readme, chart: target)
                readmes[target.version] = readme
            }
            let generated = try await appState.generateHelmValuesForm(chart: target, values: yaml, readme: readme, model: aiModel)
            guard let parsed = try? JSONSchema(jsonString: generated.schema) else {
                aiError = "The generated form couldn't be displayed. Try again."
                return
            }
            // Keep values that still apply to the new form.
            let previous = typedFormValues()
            form = generated
            schema = parsed
            formData = .object(properties: [:])
            setForm(previous)
            if tab == .form { seedForm() } else { tab = .form }
        } catch is CancellationError {
        } catch {
            aiError = error.localizedDescription
        }
    }

    private func autoFill() async {
        guard let form, !autoFilling else { return }
        if tab != .form { tab = .form }
        seedForm()
        autoFilling = true
        aiError = nil
        defer { autoFilling = false }
        do {
            let current = typedFormValues()
            let filled = try await appState.autoFillHelmValues(
                form: form, current: current, chart: selectedChart, release: release, namespace: namespace,
                context: context, instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines), model: aiModel
            )
            guard self.form == form else { return }
            setForm(current.merging(filled) { $1 })
            withAnimation {
                status = filled.isEmpty ? "The agent kept the current values" : "Filled \(filled.count) value(s). Review them before installing."
            }
        } catch is CancellationError {
        } catch {
            aiError = error.localizedDescription
        }
    }

    // MARK: - Draft

    private var draft: HelmInstallDraft {
        var formJSON: String?
        if form != nil, let data = try? JSONEncoder().encode(formData) { formJSON = String(data: data, encoding: .utf8) }
        return HelmInstallDraft(chart: chart.name, context: context, version: version, namespace: namespace, release: release,
                                createNamespace: createNamespace, yaml: yamlModified ? yaml : nil, form: form,
                                formValues: formJSON, updatedAt: .distantPast)
    }

    /// Nothing entered yet: the sheet's starting values and the chart's defaults.
    private func isPristine(_ draft: HelmInstallDraft) -> Bool {
        draft.yaml == nil && draft.form == nil && draft.version == initialVersion && draft.namespace == initialNamespace
            && draft.release == (Helm.validRelease(chart.shortName) ? chart.shortName : "")
    }

    private func scheduleSave() {
        guard !finished else { return }
        saveTask?.cancel()
        let snapshot = draft
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await persist(snapshot)
        }
    }

    private func saveNow() {
        saveTask?.cancel()
        guard !finished else { return }
        let snapshot = draft
        Task { await persist(snapshot) }
    }

    private func persist(_ snapshot: HelmInstallDraft) async {
        // Values that haven't loaded yet would look like an empty draft.
        guard hasYAML || snapshot.yaml != nil else { return }
        if isPristine(snapshot) {
            HelmInstallDraft.delete(chart: snapshot.chart, context: snapshot.context)
            return
        }
        var stamped = snapshot
        stamped.updatedAt = .now
        await stamped.save()
    }

    private func discardDraft() {
        saveTask?.cancel()
        HelmInstallDraft.delete(chart: chart.name, context: context)
        restoredDraft = false
        form = nil
        schema = nil
        formData = .object(properties: [:])
        instructions = ""
        release = Helm.validRelease(chart.shortName) ? chart.shortName : ""
        namespace = initialNamespace
        if version != initialVersion {
            replaceYAMLOnLoad = true
            version = initialVersion
        } else if let defaults {
            yaml = defaults
        }
        tab = .yaml
        withAnimation { status = "Draft discarded" }
    }

    // MARK: - Install

    private func install() {
        guard canInstall, let repository else { return }
        if tab == .form { syncFormToYAML() }
        installing = true
        let target = selectedChart
        let release = release, namespace = namespace, createNamespace = createNamespace
        let customYAML = (defaults == nil || yaml != defaults) && !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? yaml : nil
        let extra = overrides()
        Task {
            defer { installing = false }
            var files: HelmValuesFiles?
            defer { files?.remove() }
            do {
                var written = try HelmValuesFiles()
                files = written
                defer { files = written }
                if let customYAML { try written.add(customYAML, name: "values.yaml") }
                if !extra.isEmpty { try written.add(HelmValuesYAML.format(HelmValuesYAML.nest(extra)), name: "form-overrides.json") }
                try await helm.install(chart: target, release: release, context: context, namespace: namespace,
                                       createNamespace: createNamespace, values: written.files, repository: repository)
                finished = true
                saveTask?.cancel()
                HelmInstallDraft.delete(chart: chart.name, context: context)
                await model.refresh()
                model.notice = "Installed \(release) in \(namespace)"
                close()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
