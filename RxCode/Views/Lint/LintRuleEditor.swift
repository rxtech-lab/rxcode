import RxCodeCore
import SwiftUI

extension LintPolicy.Rule {
    var isLanguageServer: Bool { id.hasPrefix("lsp-") }

    func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedCaseInsensitiveContains(query) || id.localizedCaseInsensitiveContains(query)
    }

    var sidebarTitle: String {
        let suffix = " LSP"
        return isLanguageServer && title.hasSuffix(suffix) ? String(title.dropLast(suffix.count)) : title
    }

    var title: String {
        switch id {
        case "max-folder-files": "Folder size"
        case "max-file-lines": "File length"
        case "swiftui-missing-environment": "SwiftUI environment"
        case "naming": "Naming"
        case "layout": "Project layout"
        case "native": "Native linters"
        case "go-structure": "Go structure"
        case "boundaries": "Interfaces"
        default: schema["title"]?.stringValue ?? id.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    var symbol: String {
        if id == "lsp-swift" { return "swift" }
        if isLanguageServer { return "server.rack" }
        return switch id {
        case "max-folder-files": "folder"
        case "max-file-lines": "doc.text"
        case "swiftui-missing-environment": "swift"
        case "naming": "textformat"
        case "layout": "rectangle.3.group"
        case "native": "wrench.and.screwdriver"
        case "go-structure": "chevron.left.forwardslash.chevron.right"
        case "boundaries": "arrow.triangle.branch"
        default: "list.bullet"
        }
    }

    var summary: String? {
        switch id {
        case "max-folder-files": "Count files directly inside each folder. Files in subfolders count toward their own limits."
        case "max-file-lines": "Count physical lines in each file, including blank lines."
        case "swiftui-missing-environment": "Check each scene and preview for the observable models its views require."
        case "naming": "Set file and folder names by language. Edit the source for path overrides."
        case "layout": "Require files and limit which paths belong in the project."
        case "native": "Use each project's configured linters. Missing tools appear in coverage."
        case "go-structure": "Check declarations, functions and module boundaries in Go source files."
        case "boundaries": "Check parameter types at named function boundaries in Swift, TypeScript, JavaScript and Python."
        default: schema["description"]?.stringValue
        }
    }

    var keys: [String] {
        let names = schema["properties"]?.objectValue?.keys.map { $0 } ?? []
        let first = isLanguageServer ? ["server", "checks", "minimumSeverity"] : []
        return first.filter(names.contains)
            + names.filter { !first.contains($0) && $0 != "include" }.sorted()
            + names.filter { $0 == "include" }
    }
}

struct LintRuleIcon: View {
    let rule: LintPolicy.Rule
    let size: CGFloat

    private var tint: Color {
        switch rule.id {
        case "max-folder-files": .blue
        case "max-file-lines": .indigo
        case "swiftui-missing-environment", "lsp-swift": .orange
        case "layout": .teal
        case "naming": .purple
        case "go-structure": .cyan
        case "boundaries": .mint
        default: rule.isLanguageServer ? .indigo : .gray
        }
    }

    var body: some View {
        Image(systemName: rule.symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.25))
            .accessibilityHidden(true)
    }
}

struct LintRuleEditor: View {
    let workspace: LintWorkspace
    let editSource: () -> Void
    @State private var editingPresets = false
    @State private var confirmingRemoval = false

    var body: some View {
        if let rule = workspace.resolved?.catalog.first(where: { $0.id == workspace.selectedRule }),
           let setting = workspace.setting {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .top, spacing: 16) {
                        LintRuleIcon(rule: rule, size: 54)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(rule.title).font(.title.bold())
                            if let summary = rule.summary {
                                Text(summary).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    group("Behavior") {
                        field("Status", hint: source("enabled", setting.enabled ? "Enabled" : "Disabled")) {
                            Picker("Status", selection: Binding(get: {
                                workspace.override("enabled")?.boolValue.map { $0 ? 1 : 0 } ?? -1
                            }, set: { workspace.set("enabled", to: $0 == -1 ? nil : .bool($0 == 1)) })) {
                                Text("Inherit").tag(-1)
                                Text("Enabled").tag(1)
                                Text("Disabled").tag(0)
                            }.pickerStyle(.segmented).labelsHidden().frame(width: 242)
                        }
                        Divider()
                        field("Severity", hint: source("severity", setting.severity.capitalized)) {
                            Picker("Severity", selection: Binding(
                                get: { workspace.override("severity")?.stringValue ?? "" },
                                set: { workspace.set("severity", to: $0.isEmpty ? nil : .string($0)) }
                            )) {
                                Text("Inherit").tag("")
                                Text("Warning").tag("warning")
                                Text("Error").tag("error")
                            }.pickerStyle(.segmented).labelsHidden().frame(width: 242)
                        }
                    }
                    if !rule.keys.isEmpty || rule.id == "swiftui-missing-environment" {
                        group("Options") {
                            ForEach(rule.keys, id: \.self) { key in
                                if let definition = rule.schema["properties"]?[key] {
                                    if key != rule.keys.first { Divider() }
                                    option(rule: rule, key: key, definition: definition, value: setting.options[key])
                                }
                            }
                            if rule.id == "swiftui-missing-environment" {
                                if !rule.keys.isEmpty { Divider() }
                                let scope = workspace.resolved?.sources?["scheme"] ?? "catalog"
                                field("Xcode scheme", hint: "\(workspace.resolved?.scheme.nilIfBlank ?? "Automatic") · \(scope.capitalized)") {
                                    TextField("Automatic", text: Binding(
                                        get: { workspace.draft["scheme"]?.stringValue ?? "" },
                                        set: { workspace.update("scheme", to: $0.isEmpty ? nil : .string($0)) }
                                    )).textFieldStyle(.roundedBorder).frame(maxWidth: 242)
                                }
                            }
                        }
                    }
                    if let fetcher = workspace.override("fetcher")?.stringValue {
                        group("Installation") {
                            LabeledContent("Source", value: fetcher).padding(.vertical, 13)
                            if let version = workspace.override("version")?.stringValue {
                                Divider()
                                LabeledContent("Version", value: version).padding(.vertical, 13)
                            }
                            if let digest = workspace.override("sha256")?.stringValue {
                                Divider()
                                LabeledContent("SHA-256") {
                                    Text(digest).font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.vertical, 13)
                            }
                        }
                    }
                    if workspace.draft["rules"]?[rule.id] != nil {
                        Button("Remove Rule", systemImage: "trash", role: .destructive) {
                            confirmingRemoval = true
                        }
                        .confirmationDialog("Remove \(rule.title) from \(workspace.scope) settings?",
                                            isPresented: $confirmingRemoval, titleVisibility: .visible) {
                            Button("Remove Rule", role: .destructive) { workspace.removeRule(rule.id) }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This clears all overrides for this rule. Inherited settings may still enable it.")
                        }
                    }
                    if let message = workspace.validationError {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(ClaudeTheme.statusWarning)
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(28)
                .frame(maxWidth: .infinity)
            }
            .id(rule.id)
            .disabled(workspace.busy)
        } else {
            ContentUnavailableView("Select a Rule", systemImage: "checklist")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 0, content: content)
                .padding(.horizontal, 16)
                .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary) }
        }
    }

    private func source(_ key: String, _ value: String) -> String {
        let layer = workspace.setting?.sources[key] ?? "catalog"
        return "\(value) · \(layer.capitalized)"
    }

    private func field<Content: View>(
        _ title: String, hint: String, multiline: Bool = false, @ViewBuilder content: () -> Content
    ) -> some View {
        let layout = multiline ? AnyLayout(VStackLayout(alignment: .leading, spacing: 9)) : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                Text(hint).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true).help(hint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            content()
        }
        .padding(.vertical, 13)
    }

    private func option(rule: LintPolicy.Rule, key: String, definition: JSONValue, value: JSONValue?) -> some View {
        let fallback = key.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
        let title = definition["title"]?.stringValue ?? fallback.capitalized
        let selected = workspace.override(key, option: true)
        let effective = value ?? definition["default"] ?? .null
        let displayed = workspace.optionSelection(key, defaultValue: definition["default"] ?? .null)
        let naming = rule.id == "naming" && key == "presets"
        let summary = naming ? effective.objectValue?.keys.sorted().map(LintNamingPresets.title).joined(separator: ", ") : nil
        let hint = source("options." + key, summary?.nilIfBlank ?? display(effective))
        let assign: @MainActor @Sendable (JSONValue) -> Void = { [workspace] in
            workspace.set(key, to: $0, option: true)
        }
        let multiline = ["array", "string"].contains(definition["type"]?.stringValue) && definition["enum"] == nil
        return field(title, hint: hint, multiline: multiline) {
            HStack(alignment: .firstTextBaseline) {
                if naming, let languages = definition["properties"]?.objectValue?.keys.sorted(), !languages.isEmpty,
                   let styles = rule.schema["$defs"]?["style"]?["enum"]?.arrayValue?.compactMap(\.stringValue), !styles.isEmpty,
                   let values = displayed.objectValue {
                    Button("Edit Presets…") { editingPresets = true }
                        .accessibilityIdentifier("edit-naming-presets")
                        .sheet(isPresented: $editingPresets) {
                            LintNamingPresetEditor(languages: languages, styles: styles, values: values, apply: assign)
                        }
                } else if let choices = definition["enum"]?.arrayValue {
                    Picker(title, selection: Binding(get: { displayed }, set: assign)) {
                        ForEach(choices, id: \.self) { choice in Text(display(choice)).tag(choice) }
                    }
                    .labelsHidden().frame(maxWidth: 242)
                } else {
                    switch definition["type"]?.stringValue {
                    case "integer":
                        let count = Binding(
                            get: { displayed.numberValue.flatMap(Int.init(exactly:)) ?? 0 },
                            set: { assign(.number(Double($0))) }
                        )
                        let minimum = definition["minimum"]?.numberValue.flatMap(Int.init(exactly:)) ?? Int.min
                        let maximum = definition["maximum"]?.numberValue.flatMap(Int.init(exactly:)) ?? Int.max
                        TextField(title, value: count, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder).frame(width: 90)
                        if minimum <= maximum {
                            Stepper(title, value: count, in: minimum...maximum).labelsHidden()
                        }
                    case "boolean":
                        Toggle(title, isOn: Binding(
                            get: { displayed.boolValue ?? false }, set: { assign(.bool($0)) }
                        )).labelsHidden().toggleStyle(.switch)
                    case "string":
                        TextField(title, text: Binding(get: { displayed.stringValue ?? "" }, set: { assign(.string($0)) }))
                            .textFieldStyle(.roundedBorder)
                    case "array" where definition["items"]?["enum"]?.arrayValue != nil:
                        let choices = definition["items"]?["enum"]?.arrayValue ?? []
                        let values = displayed.arrayValue ?? []
                        VStack(alignment: .leading) {
                            ForEach(choices, id: \.self) { choice in
                                Toggle(display(choice), isOn: Binding(
                                    get: { values.contains(choice) },
                                    set: { assign(.array($0 ? values + [choice] : values.filter { $0 != choice })) }
                                )).toggleStyle(.checkbox)
                            }
                        }
                    case "array" where definition["items"]?["type"]?.stringValue == "string":
                        TextField("One value per line", text: Binding(get: {
                            displayed.arrayValue?.compactMap(\.stringValue).joined(separator: "\n") ?? ""
                        }, set: {
                            assign(.array($0.isEmpty ? [] : $0.components(separatedBy: "\n").map(JSONValue.string)))
                        }), axis: .vertical)
                        .lineLimit(2...6)
                        .font(.system(.body, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .help("One value per line. Use Option-Return to add a line.")
                    default:
                        Button("Edit in Source…", action: editSource)
                    }
                }
                if selected != nil {
                    Button("Inherit") { workspace.set(key, to: nil, option: true) }
                        .buttonStyle(.link).fixedSize()
                }
            }
        }
    }

    private func display(_ value: JSONValue) -> String {
        switch value {
        case let .bool(flag): flag ? "On" : "Off"
        case let .string(text): text
        case let .array(values): values.isEmpty ? "None" : values.map(display).joined(separator: ", ")
        case let .object(values): values.isEmpty ? "None" : values.keys.sorted().joined(separator: ", ")
        default: value.description
        }
    }
}

private extension String {
    var nilIfBlank: String? { isEmpty ? nil : self }
}

struct LintRuleSearch: View {
    @Binding var search: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search rules", text: $search).textFieldStyle(.plain)
            if !search.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
    }
}

struct LintRulePicker: View {
    let workspace: LintWorkspace
    let projectName: String
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let rules = workspace.availableRules.filter { $0.matches(search) }
        NavigationStack {
            List {
                section("Rules", rules: rules.filter { !$0.isLanguageServer })
                section("Language Servers", rules: rules.filter(\.isLanguageServer))
            }
            .listStyle(.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if rules.isEmpty {
                    ContentUnavailableView.search(text: search)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Add Rule")
            .navigationSubtitle(projectName)
            .safeAreaInset(edge: .top, spacing: 0) {
                LintRuleSearch(search: $search)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .frame(minWidth: 540, idealWidth: 610, maxWidth: .infinity,
               minHeight: 400, idealHeight: 520, maxHeight: .infinity)
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, rules: [LintPolicy.Rule]) -> some View {
        if !rules.isEmpty {
            Section(title) {
                ForEach(rules) { rule in
                    HStack(spacing: 14) {
                        LintRuleIcon(rule: rule, size: 34)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(rule.sidebarTitle).font(.headline)
                                if let setting = workspace.resolved?.effective[rule.id], setting.enabled {
                                    Text("Enabled · \((setting.sources["enabled"] ?? "catalog").capitalized)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let summary = rule.summary {
                                Text(summary).font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 4)
                        Button("Add") {
                            workspace.addRule(rule.id)
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Add \(rule.title)")
                        .accessibilityIdentifier("add-lint-rule-\(rule.id)")
                    }
                    .padding(.vertical, 7)
                }
            }
        }
    }
}
