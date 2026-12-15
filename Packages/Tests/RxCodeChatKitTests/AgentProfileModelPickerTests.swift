import RxCodeCore
import SwiftUI
import Testing
import ViewInspector
@testable import RxCodeChatKit

@MainActor
struct AgentProfileModelPickerTests {
    @Test("Subagent selection follows, pins and resets without changing the conversation")
    func chooseSubagent() throws {
        let main = TaskAgentConfig(provider: .claudeCode, model: "opus")
        let profile = Binding(wrappedValue: AgentProfile(name: "Atlas", agent: main))
        let sections = [AgentProvider.claudeCode, .codex, .acp, .localAgent, .flowcy].map { provider in
            AgentModelSection(id: provider.rawValue, title: provider.rawValue, provider: provider,
                              models: [.init(provider: provider, id: "shared", displayName: "Shared")])
        }
        func subagentPicker() throws -> InspectableView<ViewType.Picker> {
            let view = AgentProfileModelPickers(profile: profile, sections: sections)
            let pickers = try view.inspect().findAll(ViewType.Picker.self)
            try #require(pickers.count == 2)
            return pickers[1]
        }
        #expect(try subagentPicker().selectedValue(String.self) == "")
        for model in sections.flatMap(\.models) {
            try subagentPicker().select(value: model.key)
            #expect(profile.wrappedValue.helperAgent == TaskAgentConfig(provider: model.provider, model: model.id))
            #expect(try subagentPicker().selectedValue(String.self) == model.key)
        }
        try subagentPicker().select(value: "follow")
        #expect(profile.wrappedValue.helperFollowsAgent == true)
        #expect(profile.wrappedValue.helperAgent == nil)
        #expect(try subagentPicker().selectedValue(String.self) == "follow")
        try subagentPicker().select(value: "")
        #expect(profile.wrappedValue.helperFollowsAgent == false)
        #expect(profile.wrappedValue.helperAgent == nil)
        #expect(profile.wrappedValue.agent == main)
    }
}
