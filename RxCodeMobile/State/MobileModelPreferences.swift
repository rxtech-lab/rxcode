import Foundation
import RxCodeCore
import RxCodeSync

extension MobileSettingsSnapshot {
    /// Flat model list synced from the desktop. Used only as a fallback when the
    /// paired desktop is too old to send structured `modelSections`.
    private var flatModels: [AgentModel] {
        availableModels ?? []
    }

    /// Model picker sections mirroring the desktop layout: Claude Code, Codex,
    /// and one section per enabled ACP client. Falls back to grouping the flat
    /// model list by provider when paired with a desktop that predates
    /// `modelSections` in the sync protocol.
    var pickerSections: [AgentModelSection] {
        if let sections = modelSections, !sections.isEmpty {
            return sections
        }
        var seen: [AgentProvider] = []
        for model in flatModels where !seen.contains(model.provider) {
            seen.append(model.provider)
        }
        return seen.map { provider in
            AgentModelSection(
                id: provider.rawValue,
                title: provider.displayNameText,
                provider: provider,
                models: flatModels.filter { $0.provider == provider }
            )
        }
    }

    func reasoningLevels(for provider: AgentProvider?, model: String?) -> [ReasoningLevel] {
        guard let provider, let model else { return [] }
        return reasoningLevelsByModel?[AgentModel.key(for: model, provider: provider)] ?? []
    }

    func defaultEffortTitle(for provider: AgentProvider?, model: String?) -> String {
        let levels = reasoningLevels(for: provider, model: model)
        if let level = levels.first(where: { $0.id == selectedEffort }) {
            return String(localized: "Settings (\(level.displayName))")
        }
        return String(localized: "Agent default")
    }
}

enum MobileModelPreferences {
    private static let key = "mobile.lastModelSelection"

    static func selection(in settings: MobileSettingsSnapshot?, defaults: UserDefaults = .standard) -> TaskAgentConfig? {
        guard let settings,
              let data = defaults.data(forKey: key),
              var pick = try? JSONDecoder().decode(TaskAgentConfig.self, from: data),
              let provider = pick.provider, let model = pick.model
        else { return nil }
        let catalog = settings.modelSections?.flatMap(\.models) ?? []
        let models = catalog.isEmpty ? settings.availableModels ?? [] : catalog
        guard models.contains(where: { $0.provider == provider && $0.id == model }) else { return nil }
        if !settings.reasoningLevels(for: provider, model: model).contains(where: { $0.id == pick.effort }) {
            pick.effort = nil
        }
        return pick
    }

    static func remember(provider: AgentProvider?, model: String?, effort: String?, defaults: UserDefaults = .standard) {
        guard let provider, let model else {
            defaults.removeObject(forKey: key)
            return
        }
        let pick = TaskAgentConfig(provider: provider, model: model, effort: effort)
        if let data = try? JSONEncoder().encode(pick) {
            defaults.set(data, forKey: key)
        }
    }
}
