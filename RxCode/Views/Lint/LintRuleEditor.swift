import RxCodeCore
import SwiftUI

extension LintPolicy.Rule {
    var isLanguageServer: Bool { id.hasPrefix("lsp-") }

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
        case "naming": "Set file and folder conventions independently. Edit the source to customize language presets and path overrides."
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

struct LintRuleEditor: View {
    let workspace: LintWorkspace
    let editSource: () -> Void

    var body: some View {
        if let rule = workspace.policy?.catalog.first(where: { $0.id == workspace.selectedRule }),
           let setting = workspace.setting {
            ScrollView {
                VStack(alignment: .leading, spacing: 19) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(rule.title).font(.title2.bold())
                        if let summary = rule.summary {
                            Text(summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                    field("Status", hint: source("enabled", setting.enabled ? "Enabled" : "Disabled")) {
                        Picker("Status", selection: Binding(get: {
                            workspace.override("enabled")?.boolValue.map { $0 ? 1 : 0 } ?? -1
                        }, set: { workspace.set("enabled", to: $0 == -1 ? nil : .bool($0 == 1)) })) {
                            Text("Inherit").tag(-1)
                            Text("Enabled").tag(1)
                            Text("Disabled").tag(0)
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                    field("Severity", hint: source("severity", setting.severity.capitalized)) {
                        Picker("Severity", selection: Binding(
                            get: { workspace.override("severity")?.stringValue ?? "" },
                            set: { workspace.set("severity", to: $0.isEmpty ? nil : .string($0)) }
                        )) {
                            Text("Inherit").tag("")
                            Text("Warning").tag("warning")
                            Text("Error").tag("error")
                        }.labelsHidden()
                    }
                    if !rule.keys.isEmpty { Divider() }
                    ForEach(rule.keys, id: \.self) { key in
                        if let definition = rule.schema["properties"]?[key] {
                            option(key: key, definition: definition, value: setting.options[key])
                        }
                    }
                    if rule.id == "swiftui-missing-environment" {
                        let scope = workspace.resolved?.sources?["scheme"] ?? "catalog"
                        field("Xcode scheme", hint: "\(workspace.resolved?.scheme.nilIfBlank ?? "Automatic") · \(scope.capitalized)") {
                            TextField("Automatic", text: Binding(
                                get: { workspace.draft["scheme"]?.stringValue ?? "" },
                                set: { workspace.update("scheme", to: $0.isEmpty ? nil : .string($0)) }
                            )).textFieldStyle(.roundedBorder)
                        }
                    }
                    if let message = workspace.validationError {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(rule.id)
            .disabled(workspace.busy)
        }
    }

    private func source(_ key: String, _ value: String) -> String {
        let layer = workspace.setting?.sources[key] ?? "catalog"
        return "\(value) · \(layer.capitalized)"
    }

    private func field<Content: View>(_ title: String, hint: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).fontWeight(.medium)
            content()
            Text(hint).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                .fixedSize(horizontal: false, vertical: true).help(hint)
        }
    }

    private func option(key: String, definition: JSONValue, value: JSONValue?) -> some View {
        let fallback = key.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
        let title = definition["title"]?.stringValue ?? fallback.capitalized
        let selected = workspace.override(key, option: true)
        let effective = value ?? definition["default"] ?? .null
        let displayed = workspace.optionSelection(key, defaultValue: definition["default"] ?? .null)
        let hint = source("options." + key, display(effective))
        let assign: @MainActor @Sendable (JSONValue) -> Void = { [workspace] in
            workspace.set(key, to: $0, option: true)
        }
        return field(title, hint: hint) {
            HStack(alignment: .firstTextBaseline) {
                if let choices = definition["enum"]?.arrayValue {
                    Picker(title, selection: Binding(get: { displayed }, set: assign)) {
                        ForEach(choices, id: \.self) { choice in Text(display(choice)).tag(choice) }
                    }
                    .labelsHidden()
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
                        Stepper(title, value: count, in: minimum...maximum).labelsHidden()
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
                    Button("Inherit") { workspace.set(key, to: nil, option: true) }.buttonStyle(.link)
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
