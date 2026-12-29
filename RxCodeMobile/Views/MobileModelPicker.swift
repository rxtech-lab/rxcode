import RxCodeChatKit
import OSLog
import RxCodeCore
import SwiftUI

/// Keep the presentation and selection stable while the host finishes discovery.
struct MobileModelPickerSnapshot: Identifiable {
    let id = UUID()
    let selectedProvider: AgentProvider?
    let selectedModelID: String?
    var showsRuntimePicker = true
}

struct MobileModelPicker: View {
    @Environment(\.dismiss) private var dismiss
    let snapshot: MobileModelPickerSnapshot
    let sections: [AgentModelSection]
    let onSelect: (AgentModel) -> Void
    @State private var search = ""
    private static let logger = Logger(subsystem: "com.idealapp.RxCodeMobile", category: "ModelPicker")

    private var filteredSections: [AgentModelSection] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sections }
        return sections.compactMap { section in
            let models = section.models.filter {
                section.title.localizedCaseInsensitiveContains(query)
                    || $0.displayName.localizedCaseInsensitiveContains(query)
                    || $0.id.localizedCaseInsensitiveContains(query)
            }
            guard !models.isEmpty else { return nil }
            return AgentModelSection(id: section.id, title: section.title, provider: section.provider,
                                     iconURL: section.iconURL, models: models)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if snapshot.showsRuntimePicker { RuntimeDestinationPicker() }
                ForEach(filteredSections) { section in
                    Section {
                        ForEach(section.models, id: \.key) { model in
                            Button {
                                MobileHaptics.buttonTap()
                                onSelect(model)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(model.displayName).foregroundStyle(.primary)
                                    Spacer()
                                    if snapshot.selectedProvider == model.provider,
                                       snapshot.selectedModelID == model.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                        }
                    } header: {
                        HStack {
                            Text(section.title)
                            if RemoteAgents.isLoadingModels(for: section.models.first) {
                                ProgressView().controlSize(.small).accessibilityLabel("Loading models")
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("mobile-model-list")
            .overlay {
                if filteredSections.allSatisfy({ $0.models.isEmpty }) {
                    ContentUnavailableView("No Models", systemImage: "cpu",
                                           description: Text("No models match the current selection."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .searchable(text: $search, prompt: "Search models")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .onAppear {
            Self.logger.debug("PERFORMANCE: mobile model picker opened sections=\(sections.count, privacy: .public) models=\(sections.reduce(0) { $0 + $1.models.count }, privacy: .public)")
        }
    }
}
