import AgentManagementUI
import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import TipKit

struct ChatModelControls: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    private var modelSelection: (provider: AgentProvider, model: String) {
        appState.effectiveModelSelection(in: windowState)
    }

    private var effortSelection: Binding<String?> {
        Binding(
            get: { appState.effectiveSessionEffort(in: windowState) },
            set: { appState.setSessionEffort($0, in: windowState) }
        )
    }

    @State private var isPresented = false
    @State private var choosingModel = false
    /// The paired runtime shown in the popover. Nil shows this Mac.
    @State private var machine: String?
    @State private var checkingMachines = true
    @State private var accountSheet: AgentSettingsSheet?
    @State private var accountError: String?

    var body: some View {
        let (provider, model) = modelSelection
        let acpClientReady = provider != .acp
            || appState.acpSelectionParts(for: model).map { parts in
                appState.acpClients.contains { $0.id == parts.clientId && $0.enabled }
            } ?? false
        let title = appState.modelDisplayLabel(model, provider: provider)
        let levels = appState.reasoningLevels(for: provider, model: model)
        let speed = appState.fastModeDefaults[provider]?[model].map { initial in
            Binding<Bool>(
                get: { appState.fastModeOverride(provider: provider, model: model, in: windowState) ?? initial },
                set: { appState.setFastMode($0, provider: provider, model: model, in: windowState) }
            )
        }
        let fast = speed?.wrappedValue == true
        let hasControls = !levels.isEmpty || speed != nil
        let effortID = effortSelection.wrappedValue
        let selected = levels.first { $0.id == effortID }
        let settingsLevel = levels.first { appState.selectedEffort != "auto" && $0.id == appState.selectedEffort }
        let selectedIndex = levels.firstIndex { $0.id == (selected?.id ?? settingsLevel?.id) }
        let fallback = appState.defaultEffortTitle(for: provider, model: model)
        let effort = selected?.displayName ?? fallback
        let summary = [provider.displayNameText, title, levels.isEmpty ? nil : effort, fast ? String(localized: "Fast") : nil]
            .compactMap { $0 }.joined(separator: " · ")

        Button {
            choosingModel = !hasControls
            machine = selectedMachine
            isPresented = true
        } label: {
            HStack(spacing: 5) {
                if fast { Image(systemName: "bolt.fill").foregroundStyle(.orange) }
                Text(verbatim: title)
                    .truncationMode(.middle)
                if !levels.isEmpty {
                    Text(selected?.displayName ?? settingsLevel?.displayName ?? String(localized: "Default"))
                        .foregroundStyle(Color.thinkingAccent(index: selectedIndex, count: levels.count))
                        .layoutPriority(1)
                }
            }
        }
        .buttonStyle(ComposerPillButtonStyle(isActive: isPresented))
        .help(summary)
        .accessibilityLabel(levels.isEmpty ? "Model" : "Model and thinking level")
        .accessibilityValue(summary)
        .accessibilityIdentifier("provider-model-menu")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 0) {
                ComposerPopoverHeader(provider: provider, model: model, machines: machines, machine: Binding(
                    get: { machine },
                    set: { choice in
                        machine = choice
                        // The current model runs somewhere else, so ask for one that runs here.
                        if choice != selectedMachine { choosingModel = true }
                    }
                )) { sheet in
                    isPresented = false
                    if let sheet { accountSheet = sheet }
                } onError: { message in
                    isPresented = false
                    accountError = message
                }
                if choosingModel || !hasControls {
                    modelList(provider: provider, model: model, canGoBack: hasControls)
                } else {
                    ThinkingLevelPicker(
                        modelTitle: title, levels: levels, selection: effortSelection, speed: speed,
                        defaultTitle: fallback, settingsEffort: settingsLevel?.id,
                        chooseModel: { choosingModel = true }
                    )
                }
            }
            .task { appState.refreshLocalModelCatalogs() }
            .task(id: appState.rxUser?.id) {
                if appState.isSignedIn { await appState.refreshFlowcyModels() }
            }
            .task {
                checkingMachines = true
                await RemoteAgents.loadModels()
                checkingMachines = false
            }
        }
        .agentSettingsSheets(sheet: $accountSheet, onMessage: { _ in }, onError: { accountError = $0 })
        .alert("Agent Error", isPresented: Binding(
            get: { accountError != nil }, set: { if !$0 { accountError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(accountError ?? "")
        }
        .onChange(of: appState.agentClientManager.revision) { _, _ in
            Task { await appState.handleAgentClientManagerRevisionChange() }
        }
        .popoverTip(RxCodeTips.AgentSelectionTip(), arrowEdge: .top)
        .task(id: "\(AgentModel.key(for: model, provider: provider))|\(acpClientReady)") {
            await appState.loadReasoningLevels(for: provider, model: model,
                                               cwd: windowState.selectedProject?.path ?? NSHomeDirectory())
            guard !Task.isCancelled else { return }
            appState.reconcileSessionEffort(in: windowState, provider: provider)
        }
    }

    private var machines: [RemoteAgents.Machine] {
        appState.lockedStudioKind(in: windowState) == nil ? RemoteAgents.machines : []
    }

    private var selectedMachine: String? {
        let (provider, model) = modelSelection
        return provider == .remote ? RemoteAgentSelection(model)?.machineID : nil
    }

    private func modelList(provider: AgentProvider, model: String, canGoBack: Bool) -> some View {
        let sections = appState.availableAgentModelSections(in: windowState)
        return ComposerModelList(
            sections: sections, remote: machines.first { $0.id == machine }, refreshing: checkingMachines,
            selectedKey: AgentModel.key(for: model, provider: provider),
            goBack: canGoBack ? {
                machine = selectedMachine
                choosingModel = false
            } : nil
        ) { choice in
            appState.setSessionModel(choice.id, provider: choice.provider, in: windowState)
            choosingModel = false
            if choice.id == AppState.antigravitySetupSentinelID ||
                (appState.reasoningLevels(for: choice.provider, model: choice.id).isEmpty &&
                 appState.fastModeDefaults[choice.provider]?[choice.id] == nil) {
                isPresented = false
            }
        }
    }
}

/// The account and the machine a chat runs on, above every page of the model popover.
struct ComposerPopoverHeader: View {
    let provider: AgentProvider
    let model: String
    let machines: [RemoteAgents.Machine]
    @Binding var machine: String?
    let present: (AgentSettingsSheet?) -> Void
    let onError: (String) -> Void

    private var remote: RemoteAgents.Machine? { machines.first { $0.id == machine } }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // Accounts here belong to this Mac. A runtime keeps its own.
            if remote == nil, ComposerAccountSection.supports(provider) {
                ComposerAccountSection(provider: provider, model: model, present: present, onError: onError)
                    .layoutPriority(1)
            }
            if !machines.isEmpty {
                Spacer(minLength: 0)
                // A long account name or warning leaves room for the icon only.
                ViewThatFits(in: .horizontal) {
                    machineMenu(showsName: true)
                    machineMenu(showsName: false)
                }
                .padding(.top, 10)
                .padding(.trailing, 12)
            }
        }
        .frame(width: 278, alignment: .leading)
    }

    private func machineMenu(showsName: Bool) -> some View {
        Menu {
            Picker("Run on", selection: $machine) {
                Label("This Mac", systemImage: "desktopcomputer").tag(nil as String?)
                ForEach(machines) { machine in
                    Label(machine.name, systemImage: "server.rack").tag(Optional(machine.id))
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: remote == nil ? "desktopcomputer" : "server.rack")
                if showsName {
                    Text(verbatim: remote?.name ?? String(localized: "This Mac"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: remote == nil ? 110 : 190)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(.primary.opacity(0.07), in: .capsule)
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose where the agent runs")
        .accessibilityLabel("Run on")
        .accessibilityValue(remote?.name ?? String(localized: "This Mac"))
        .accessibilityIdentifier("composer-machine-menu")
    }
}

struct ComposerModelList: View {
    @Environment(AppState.self) private var appState: AppState?
    @Environment(\.colorSchemeContrast) private var contrast
    private let allSections: [AgentModelSection]
    /// The paired runtime whose agents are listed. Nil lists this Mac's.
    private let remote: RemoteAgents.Machine?
    private let refreshing: Bool
    let selectedKey: String
    let goBack: (() -> Void)?
    let select: (AgentModel) -> Void
    @State private var highlight: String?
    @FocusState private var focused: Bool

    init(sections: [AgentModelSection], remote: RemoteAgents.Machine?, refreshing: Bool, selectedKey: String,
         goBack: (() -> Void)?, select: @escaping (AgentModel) -> Void) {
        allSections = sections
        self.remote = remote
        self.refreshing = refreshing
        self.selectedKey = selectedKey
        self.goBack = goBack
        self.select = select
    }

    private var sections: [AgentModelSection] {
        allSections.filter { section in
            guard section.provider == .remote else { return remote == nil }
            return remote != nil && RemoteAgentSelection(section.models.first?.id)?.machineID == remote?.id
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let goBack {
                    Button("Back", systemImage: "chevron.left", action: goBack)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                }
                Text("Select model").font(.headline)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            // Models from an earlier connection stay listed only while it is being checked.
            if let remote, sections.isEmpty || (!remote.isConnected && !refreshing) {
                unavailable(remote)
            } else {
                modelList.id(remote?.id)
            }
        }
        .padding(8)
        .frame(width: 278, height: 350)
        .onChange(of: remote?.id) { highlight = nil }
    }

    @ViewBuilder private func unavailable(_ remote: RemoteAgents.Machine) -> some View {
        Group {
            if refreshing && !remote.isConnected {
                ProgressView("Connecting…")
            } else if remote.isConnected {
                ContentUnavailableView("No agents available", systemImage: "server.rack",
                    description: Text("Install an agent on \(remote.name) in Settings → Mobile, and allow this Mac to run it."))
            } else {
                ContentUnavailableView("Can’t reach \(remote.name)", systemImage: "wifi.slash",
                    description: Text("Check that the runtime is online, then open this list again."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var modelList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(sections) { section in
                        if section.id != sections.first?.id {
                            Rectangle()
                                .fill(Color.primary.opacity(contrast == .increased ? 0.55 : 0.32))
                                .frame(height: 1)
                                .padding(.horizontal, 10)
                                .padding(.top, 8)
                                .accessibilityHidden(true)
                        }
                        HStack {
                            if let url = section.iconURL { ACPIconView(url: url, size: 14) }
                            Text(section.title).font(.subheadline.weight(.semibold))
                            Spacer()
                            if RemoteAgents.isLoadingModels(for: section.models.first) {
                                ProgressView().controlSize(.mini).accessibilityLabel("Loading models")
                            }
                            if section.provider == .flowcy, let appState, appState.isSignedIn {
                                Button("Reload Flowcy Models", systemImage: "arrow.clockwise") {
                                    Task { await appState.refreshFlowcyModels(forceRefresh: true) }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.plain)
                                .disabled(appState.flowcyModelRequestID != nil)
                                .help(appState.flowcyModelError ?? "Refresh the model list from Flowcy.")
                            }
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, 8)

                        ForEach(section.models, id: \.key) { model in
                            modelRow(model).id(model.key)
                        }
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear {
                focused = true
                proxy.scrollTo(selectedKey, anchor: .center)
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .return]) { key in
                let models = sections.flatMap(\.models)
                guard !models.isEmpty else { return .ignored }
                let index = models.firstIndex { $0.key == (highlight ?? selectedKey) } ?? 0
                if key.key == .return {
                    select(models[index])
                } else {
                    let step = key.key == .upArrow ? -1 : 1
                    let next = models[(index + step + models.count) % models.count].key
                    highlight = next
                    proxy.scrollTo(next)
                }
                return .handled
            }
        }
    }

    private func modelRow(_ model: AgentModel) -> some View {
        Button { select(model) } label: {
            HStack {
                Text(model.displayName).lineLimit(1).truncationMode(.middle)
                Spacer()
                if selectedKey == model.key {
                    Image(systemName: "checkmark").fontWeight(.medium)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(.primary.opacity(highlight == model.key ? 0.09 : 0), in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { highlight = model.key }
            else if highlight == model.key { highlight = nil }
        }
        .help(model.description.isEmpty ? model.displayName : model.description)
        .accessibilityAddTraits(selectedKey == model.key ? .isSelected : [])
        .accessibilityIdentifier("composer-model-\(model.key)")
    }
}

struct ThinkingLevelPicker: View {
    let modelTitle: String
    let levels: [ReasoningLevel]
    @Binding var selection: String?
    let speed: Binding<Bool>?
    let defaultTitle: String
    let settingsEffort: String?
    let chooseModel: () -> Void

    var body: some View {
        ThinkingLevelSlider(levels: levels, selection: $selection, settingsEffort: settingsEffort,
                            defaultTitle: defaultTitle) { title, tint in
            VStack(spacing: 2) {
                Text(levels.isEmpty ? String(localized: "Fast mode") : title)
                    .font(.headline)
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .padding(.horizontal, 28)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        if let speed {
                            Button {
                                speed.wrappedValue.toggle()
                            } label: {
                                Image(systemName: speed.wrappedValue ? "bolt.fill" : "bolt")
                                    .foregroundStyle(speed.wrappedValue ? Color.orange : Color.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .help(speed.wrappedValue ? "Turn off Fast mode" : "Turn on Fast mode (may use more credits)")
                            .accessibilityLabel("Fast mode")
                            .accessibilityValue(speed.wrappedValue ? "On" : "Off")
                            .accessibilityIdentifier("composer-fast-mode")
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if !levels.isEmpty {
                            Button("Reset thinking level", systemImage: "arrow.counterclockwise") { selection = nil }
                                .disabled(selection == nil)
                                .help("Reset to \(defaultTitle)")
                                .accessibilityIdentifier("composer-effort-reset")
                        }
                    }
                    .labelStyle(.iconOnly)
                Button(action: chooseModel) {
                    HStack(spacing: 4) {
                        Text(modelTitle).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    }
                    .contentShape(Rectangle())
                }
                .help("Select model")
                .accessibilityIdentifier("composer-choose-model")
            }
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 278)
    }
}
