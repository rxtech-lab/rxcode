import RxCodeCore
import SwiftUI

nonisolated struct LintNamingPresets: Equatable {
    private(set) var values: [String: JSONValue]

    mutating func set(_ style: String, for key: String, language: String) {
        var fields = values[language]?.objectValue ?? [:]
        fields[key] = style.isEmpty ? nil : .string(style)
        values[language] = fields.isEmpty ? nil : .object(fields)
    }

    static func title(_ language: String) -> String {
        switch language {
        case "javascript": "JavaScript"
        case "typescript": "TypeScript"
        default: language.capitalized
        }
    }
}

struct LintNamingPresetEditor: View {
    let languages: [String]
    let styles: [String]
    let original: LintNamingPresets
    let apply: (JSONValue) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?
    @State private var draft: LintNamingPresets

    init(languages: [String], styles: [String], values: [String: JSONValue], apply: @escaping (JSONValue) -> Void) {
        self.languages = languages
        self.styles = styles
        self.apply = apply
        let initial = LintNamingPresets(values: values)
        original = initial
        _draft = State(initialValue: initial)
        _selection = State(initialValue: languages.first { values[$0] != nil } ?? languages.first)
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                List(languages, id: \.self, selection: $selection) { language in
                    Text(LintNamingPresets.title(language))
                        .badge(draft.values[language]?.objectValue?.count ?? 0)
                        .tag(language)
                }
                .listStyle(.sidebar)
                .frame(width: 180)
                Divider()
                if let language = selection ?? languages.first {
                    settings(language).id(language)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Language Presets")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if draft != original { apply(.object(draft.values)) }
                        dismiss()
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(minWidth: 620, idealWidth: 680, maxWidth: .infinity,
               minHeight: 400, idealHeight: 440, maxHeight: .infinity)
        .interactiveDismissDisabled(draft != original)
    }

    private func settings(_ language: String) -> some View {
        Form {
            Section {
                picker("Filenames", key: "files", language: language)
                picker("Folder names", key: "folders", language: language)
                if language == "javascript" || language == "typescript" {
                    picker("Components", key: "components", language: language)
                }
                if language != "swift" {
                    picker("Test files", key: "tests", language: language)
                }
            } header: {
                Text(LintNamingPresets.title(language)).font(.title2.bold())
            } footer: {
                Text("Default follows language and project conventions. Any skips this check. Path overrides apply last.")
            }
        }
        .formStyle(.grouped)
    }

    private func picker(_ title: String, key: String, language: String) -> some View {
        Picker(title, selection: Binding(
            get: { draft.values[language]?[key]?.stringValue ?? "" },
            set: { draft.set($0, for: key, language: language) }
        )) {
            Text("Default").tag("")
            Divider()
            ForEach(styles, id: \.self) { style in
                Text(style == "any" ? "Any" : style).tag(style)
            }
        }
        .accessibilityIdentifier("naming-\(language)-\(key)")
    }
}
