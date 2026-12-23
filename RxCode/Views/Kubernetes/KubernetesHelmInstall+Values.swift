import JSONSchemaForm
import RxCodeCore
import SwiftUI

extension HelmInstallView {
    enum Tab: String, CaseIterable, Identifiable {
        case yaml = "Values YAML"
        case form = "Form"
        var id: Self { self }
    }

    // MARK: - Form ↔ YAML

    private func formLeaves() -> [[String]: JSONValue] {
        guard let data = try? JSONEncoder().encode(formData),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [:] }
        return HelmValuesYAML.flatten(value)
    }

    /// Form values coerced to their field types, limited to the form's fields.
    func typedFormValues() -> [[String]: JSONValue] {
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

    func setForm(_ leaves: [[String]: JSONValue]) {
        let json = HelmValuesYAML.format(HelmValuesYAML.nest(leaves))
        if let value = try? FormData.fromJSONString(json), value != formData { formData = value }
    }

    /// Loads the YAML's current values into the form.
    func seedForm() {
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

    func syncFormToYAML() {
        guard tab == .form, form != nil, hasYAML else { return }
        let updated = HelmValuesYAML.apply(typedFormValues(), to: yaml).yaml
        if updated != yaml { yaml = updated }
    }

    /// Form values the YAML has no line for, minus unchanged defaults.
    func overrides() -> [[String]: JSONValue] {
        guard let form else { return [:] }
        let missing = HelmValuesYAML.apply(typedFormValues(), to: yaml).missing
        return missing.filter { path, value in
            if value == .string("") { return false }
            guard let field = form.fields.first(where: { $0.path == path }) else { return false }
            return field.defaultValue.flatMap { HelmValuesForm.coerce($0, to: field.type) } != value
        }
    }
}
