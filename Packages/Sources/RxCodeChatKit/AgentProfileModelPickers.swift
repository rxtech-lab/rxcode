import RxCodeCore
import SwiftUI

/// Both pickers use the same provider-qualified catalog, including ACP clients.
public struct AgentProfileModelPickers: View {
    @Binding private var profile: AgentProfile
    private let sections: [AgentModelSection]

    public init(profile: Binding<AgentProfile>, sections: [AgentModelSection]) {
        _profile = profile
        self.sections = sections
    }

    public var body: some View {
        picker("Agent model", isHelper: false)
            .accessibilityIdentifier("agent-model")
        picker("Subagent model", isHelper: true)
            .accessibilityIdentifier("agent-subagent-model")
    }

    private func picker(_ title: LocalizedStringKey, isHelper: Bool) -> some View {
        let models = sections.flatMap(\.models)
        let config = isHelper ? profile.helperAgent : profile.agent
        let currentKey = config?.model.map { AgentModel.key(for: $0, provider: config?.provider ?? .claudeCode) }
        let selection = Binding<String>(get: {
            if isHelper && profile.helperFollowsAgent == true { return "follow" }
            return currentKey ?? ""
        }, set: { key in
            let model = models.first { $0.key == key }
            guard model != nil || key.isEmpty || (isHelper && key == "follow") else { return }
            let choice = model.map { TaskAgentConfig(provider: $0.provider, model: $0.id) }
            if isHelper {
                profile.helperFollowsAgent = key == "follow"
                profile.helperAgent = choice
            } else {
                profile.agent = choice ?? TaskAgentConfig()
            }
        })
        return AgentModelPicker(title: title, selection: selection, sections: sections, missingLabel: config?.model) {
            Text("Workspace Default").tag("")
            if isHelper { Text("Follow Agent").tag("follow") }
        }
    }
}

/// Local and remote profiles share section layout, saved selections and platform navigation.
struct AgentModelPicker<Defaults: View>: View {
    let title: LocalizedStringKey
    @Binding var selection: String
    let sections: [AgentModelSection]
    let missingLabel: String?
    @ViewBuilder var defaults: () -> Defaults

    var body: some View {
        Picker(title, selection: $selection) {
            defaults()
            if let missingLabel, !selection.isEmpty, selection != "follow",
               !sections.contains(where: { $0.models.contains { $0.key == selection } }) {
                Text(missingLabel).tag(selection)
            }
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.models, id: \.key) { Text($0.displayName).tag($0.key) }
                }
            }
        }
        #if os(iOS)
        .pickerStyle(.navigationLink)
        .sensoryFeedback(.selection, trigger: selection)
        #endif
    }
}
