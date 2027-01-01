import RxCodeCore
import RxCodeExtensionBuild
import RxCodeExtensionDistribution
import SwiftUI

struct ExtensionInstallSheet: View {
    private enum Operation {
        case install(ExtensionCatalogItem, updating: Bool)
        case enable(InstalledExtensionMetadata)
    }
    private let operation: Operation
    private var fixedWorkspace: URL?

    private var onInstalled: (() -> Void)?

    init(item: ExtensionCatalogItem, updating: Bool, onInstalled: (() -> Void)? = nil) {
        operation = .install(item, updating: updating)
        self.onInstalled = onInstalled
    }

    init(enabling item: InstalledExtensionMetadata, workspace: URL? = nil) {
        operation = .enable(item)
        fixedWorkspace = workspace
    }

    private var name: String {
        switch operation {
        case .install(let release, _): release.name
        case .enable(let item): item.name
        }
    }
    private var version: String {
        switch operation {
        case .install(let release, _): release.version
        case .enable(let item): item.manifest?.version ?? item.version ?? ""
        }
    }
    private var title: LocalizedStringKey {
        switch operation {
        case .install(_, true): "Update Extension"
        case .install(_, false): "Install Extension"
        case .enable: "Enable Extension"
        }
    }
    private var status: String {
        if case .install(let item, _) = operation { return catalog.installStatus[item.id] ?? "Activating…" }
        return "Activating…"
    }
    private var actionTitle: LocalizedStringKey {
        switch operation {
        case .install(_, true): "Update"
        case .install(_, false): "Install"
        case .enable: "Enable"
        }
    }
    private var manifest: ExtensionManifest? {
        switch operation {
        case .install(let item, _): item.manifest
        case .enable(let item): item.manifest
        }
    }

    private var usageOnly: Bool {
        guard let contributions = manifest?.contributes else { return false }
        return contributions.usageProviders?.isEmpty == false && contributions.tools?.isEmpty != false
            && contributions.inspectorPanel == nil
            && contributions.modelAdapters?.isEmpty != false
    }

    private var appWideAdapter: Bool {
        switch operation {
        case .install(let release, _):
            return VideoModelAdapterHost.bundledReleaseIDs.contains(release.id)
                || catalog.installed[release.id]?.manifest?.contributes.modelAdapters?.isEmpty == false
        case .enable(let item):
            return item.manifest?.contributes.modelAdapters?.isEmpty == false
        }
    }
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var workspace: URL?
    @State private var allProjects = false
    private var target: URL? { allProjects ? ExtensionCatalogController.rendererRoot : workspace }
    @State private var choices: [URL] = []
    @State private var installing = false
    @State private var reviewingAccess = false
    @State private var error: String?
    @State private var unknownKey = false
    private let catalog = ExtensionCatalogController.shared

    private var release: ExtensionCatalogItem? {
        switch operation {
        case .install(let item, _): item
        case .enable(let item): catalog.release(for: item)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            MarketplaceIcon(name: name, url: release?.iconURL, size: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).font(.title2.bold())
                if let release {
                    Text(verbatim: release.publisherText + " · " + version)
                    Text(verbatim: release.compatibilityText).font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(verbatim: version).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if let url = release?.imageURL { MarketplacePreview(url: url) }
        }
    }

    @ViewBuilder private var scope: some View {
        if manifest?.contributes.planSections != nil {
            LabeledContent("Availability", value: "Implementation Plans")
            Text("RxCode shares the approved plan and job resources. No project folder access is required.")
                .foregroundStyle(.secondary)
        } else if appWideAdapter {
            LabeledContent("Availability", value: "Video Studio")
        } else if usageOnly && fixedWorkspace == nil {
            LabeledContent("Availability", value: "Briefing")
        } else if let fixedWorkspace {
            LabeledContent("Project or worktree", value: fixedWorkspace.path)
        } else {
            if manifest?.isMotionSwiftRenderer == true {
                HStack {
                    Text("Project access").font(.headline)
                    Spacer()
                    Picker("Project access", selection: $allProjects) {
                        Text("All Projects").tag(true)
                        Text("One Project").tag(false)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                if allProjects {
                    Text("Each render can only use files in the active project or worktree.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !allProjects {
                HStack {
                    Picker("Project or worktree", selection: $workspace) {
                        Text("Choose a project").tag(nil as URL?)
                        ForEach(choices, id: \.self) { url in
                            Text(verbatim: url.path).tag(Optional(url))
                        }
                    }
                    .lineLimit(1).truncationMode(.middle)
                    Button("Choose Folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.begin { response in
                            if response == .OK, let url = panel.url {
                                if !choices.contains(url) { choices.append(url) }
                                workspace = url
                            }
                        }
                    }
                }
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Requested access").font(.headline)
            ForEach(manifest?.effectivePermissions ?? []) { permission in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: permission.symbol)
                        .foregroundStyle(.tint).frame(width: 18)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(permission.explanation)
                        if let values = permission.domains ?? permission.slots {
                            Text(verbatim: values.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var body: some View {
        NavigationStack {
            if reviewingAccess {
                SystemExtensionBrowser()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(name)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                    }
            } else {
                installForm
            }
        }
        .interactiveDismissDisabled(installing)
        .frame(minWidth: 540, idealWidth: 580, maxWidth: .infinity, minHeight: 460, idealHeight: 500, maxHeight: .infinity)
        .onAppear {
            if manifest?.contributes.planSections != nil { workspace = ExtensionCatalogController.rendererRoot; return }
            if appWideAdapter { workspace = AppSupport.bundleScopedURL; return }
            if let fixedWorkspace { workspace = fixedWorkspace; return }
            if let manifest, manifest.isMotionSwiftRenderer {
                allProjects = catalog.installed[manifest.id] == nil || catalog.coversAllProjects(manifest.id)
            }
            if usageOnly {
                workspace = state.activeWorkspace.storageURL.appending(path: "ExtensionUsageRoot", directoryHint: .isDirectory)
                return
            }
            let open = state.registeredWindows().compactMap { state.effectiveCwd(in: $0) }
            choices = Set(open + state.projects.filter { !$0.isGlobalChat }.map(\.path))
                .sorted().map { URL(filePath: $0, directoryHint: .isDirectory) }
            if choices.count == 1 { workspace = choices.first }
        }
        .alert("Extension installation failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            if unknownKey { Button("Check for Flowcy Updates") { UpdateService.shared.checkForUpdates() } }
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private var installForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                VStack(alignment: .leading, spacing: 8) { scope }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
                permissions
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(installing)
        .accessibilityHidden(installing)
        .overlay {
            if installing {
                ExtensionInstallProgress(name: name, version: version, icon: release?.iconURL, status: status)
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(installing) }
            ToolbarItem(placement: .confirmationAction) {
                Button { if let target { install(target) } } label: {
                    Text(actionTitle)
                }
                .disabled(installing || target == nil)
                .accessibilityIdentifier("extension.install.confirm")
            }
        }
    }

    private func install(_ workspace: URL) {
        installing = true
        Task {
            defer { installing = false }
            do {
                if usageOnly && fixedWorkspace == nil {
                    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
                }
                switch operation {
                case .install(let item, _): try await catalog.install(item, workspace: workspace, allProjects: allProjects)
                case .enable(let item):
                    guard let id = item.manifest?.id else { throw ExtensionVerificationError.invalidPayload }
                    try await catalog.setEnabled(true, id: id, workspace: workspace, allProjects: allProjects)
                }
                if let onInstalled {
                    onInstalled()
                } else if let id = manifest?.id, catalog.needsSystemEnablement.contains(id) {
                    reviewingAccess = true
                    return
                }
                dismiss()
            }
            catch ExtensionVerificationError.unknownKey {
                unknownKey = true
                error = String(localized: "Update couldn't be verified. This version of Flowcy doesn't recognize its signing key.")
            } catch { unknownKey = false; self.error = error.localizedDescription }
        }
    }
}


struct ExtensionInstallProgress: View {
    let name: String
    let version: String
    let icon: URL?
    let status: String

    var body: some View {
        VStack(spacing: 8) {
            MarketplaceIcon(name: name, url: icon, size: 64)
                .padding(.bottom, 6)
            Text(verbatim: name).font(.title2.bold())
            Text(verbatim: version).foregroundStyle(.secondary)
            ProgressView().progressViewStyle(.linear)
                .frame(width: 220).padding(.vertical, 10)
            Text(verbatim: status).font(.body.weight(.medium))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .combine)
    }
}

private extension ExtensionPermission {
    var symbol: String {
        switch id {
        case .planRead, .planAssets, .modelPicker, .agentsDiscover, .agentsRunPlanVideo, .flowcyModels, .flowcySpeech: "film"
        case .projectRead: "folder"
        case .projectExport: "film"
        case .storage: "externaldrive"
        case .network: "network"
        case .credentialsUse, .acpCredentialsUse: "key"
        case .usageLocalRead: "chart.bar"
        case .diskRead: "internaldrive"
        case .contactsRead: "person.crop.circle"
        case .vaultRead, .vaultCreate: "lock.shield"
        }
    }
}
