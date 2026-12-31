import RuntimeProtocol
import RxCodeChatKit
import RxCodeCore
import SwiftUI

@MainActor @Observable
final class ContainersModel {
    enum Page: Hashable {
        case online(ContainerImageReference)
        case local(ContainerImageReference)
        case tags(ContainerImageReference)
        case volume(String)
        case container(String, ContainerPanel = .overview)

        var title: String {
            switch self {
            case .online, .tags: "Registry Image"
            case .local: "Local Image"
            case .volume: "Volume"
            case .container: "Container"
            }
        }

        func matches(_ other: Page) -> Bool {
            switch (self, other) {
            case let (.container(lhs, _), .container(rhs, _)): lhs == rhs
            case let (.tags(lhs), .online(rhs)), let (.online(lhs), .tags(rhs)): lhs == rhs
            default: self == other
            }
        }
    }

    enum Sheet: Identifiable {
        case detail
        case reference
        case addRegistry
        case login(RegistryEndpoint, retry: ContainerAction? = nil)
        case update
        case action(ContainerAction)
        var id: String {
            switch self {
            case .detail: "Details"
            case .reference: "Image Reference"
            case .addRegistry: "Add Registry"
            case .login(let endpoint, _): "Sign In to " + endpoint.name
            case .update: "Update Runtime"
            case .action(let action): action.title
            }
        }

        var isDetail: Bool {
            if case .detail = self { return true }
            return false
        }

        var height: CGFloat {
            if case .detail = self { return 660 }
            if case .update = self { return 490 }
            if case .action(.run) = self { return 600 }
            if case .action(.recreate) = self { return 570 }
            return 420
        }
    }

    let registry: any ContainerRegistry
    private let localLifecycle: any ContainerLifecycle
    private let remoteLifecycleFactory: @Sendable (String) -> RemoteDockerLifecycle
    let system: ContainerSystem
    private(set) var target: RemoteRuntimeTarget = .local
    private(set) var remoteDockerStatus: RuntimeDockerStatus?
    var status: ContainerSystemStatus?
    private static let registryKey = "containers.customRegistries"
    private let defaults: UserDefaults
    private(set) var customRegistries: Set<RegistryEndpoint> {
        didSet { defaults.set(customRegistries.map(\.host).sorted(), forKey: Self.registryKey) }
    }
    var logins: Set<RegistryEndpoint>?
    var registries: [RegistryEndpoint] { RegistryEndpoint.all(custom: customRegistries, logins: logins) }
    var deniedTransfer: ContainerAction?
    var updating = false
    var inventory = ContainerInventory()
    let monitor = ContainerMonitor()
    private(set) var path: [ContainerInspection] = []
    var selection: ContainerInspection? { path.last }
    var inspectorPresented: Bool {
        get { selection != nil }
        set { if !newValue { path.removeAll() } }
    }

    var isRemote: Bool { target.isRemote }
    var targetName: String { target.displayName }
    var runtimeTitle: String { isRemote ? "Docker" : "Apple container" }

    var lifecycle: any ContainerLifecycle {
        switch target {
        case .local: localLifecycle
        case .remote(let machineID): remoteLifecycleFactory(machineID)
        }
    }

    var canMutate: Bool {
        guard case .remote(let machineID) = target else { return true }
        return RemoteAgents.status(for: machineID)?.permissions.contains(.maintenance) == true
    }

    func inspect(_ page: Page, related: Bool = false) {
        if !related { path.removeAll() }
        if let index = path.firstIndex(where: { $0.page == page }) {
            path.removeSubrange((index + 1)...)
        } else {
            path.append(ContainerInspection(page))
        }
    }

    func back() {
        if path.count > 1 { path.removeLast() }
    }

    func removeFromInspector(_ page: Page) {
        path.removeAll { $0.page.matches(page) }
    }

    var sheet: Sheet?
    var loading = false
    var runtimeError: String?
    var active: String?
    var notice: String?
    var failure: String?
    var refreshID = UUID()

    init(registry: any ContainerRegistry = OnlineContainerRegistry(),
         lifecycle: any ContainerLifecycle = AppleContainerLifecycle(),
         remoteLifecycleFactory: @escaping @Sendable (String) -> RemoteDockerLifecycle = { RemoteDockerLifecycle(machineID: $0) },
         system: ContainerSystem = ContainerSystem(), defaults: UserDefaults = .standard) {
        self.system = system
        self.defaults = defaults
        self.customRegistries = Set((defaults.stringArray(forKey: Self.registryKey) ?? [])
            .compactMap(RegistryEndpoint.init)).subtracting(RegistryEndpoint.presets)
        self.registry = registry
        self.localLifecycle = lifecycle
        self.remoteLifecycleFactory = remoteLifecycleFactory
    }

    func selectTarget(_ next: RemoteRuntimeTarget) {
        guard next != target else { return }
        target = next
        path.removeAll()
        sheet = nil
        status = nil
        remoteDockerStatus = nil
        logins = nil
        runtimeError = nil
        notice = nil
        failure = nil
        inventory = ContainerInventory()
        Task { await refresh() }
    }

    func fetchLogs(for item: ManagedContainerInfo) async throws -> String {
        guard case .remote(let machineID) = target else {
            throw ContainerServiceError("Use local streaming for Apple container logs.")
        }
        return try await remoteLifecycleFactory(machineID).logs(containerID: item.targetID)
    }

    func remember(_ registry: RegistryEndpoint) {
        guard !RegistryEndpoint.presets.contains(registry) else { return }
        customRegistries.insert(registry)
    }

    func forget(_ registry: RegistryEndpoint) {
        customRegistries.remove(registry)
        notice = "Removed " + registry.host
    }

    func refresh() async {
        let request = UUID()
        let activeTarget = target
        refreshID = request
        loading = true
        defer { if request == refreshID { loading = false } }
        switch activeTarget {
        case .local:
            async let status = system.status()
            async let login = system.registryLogins()
            do {
                let snapshot = try await localLifecycle.inventory()
                guard request == refreshID, target == activeTarget else { return }
                inventory = snapshot
                runtimeError = nil
            } catch {
                guard request == refreshID, target == activeTarget else { return }
                runtimeError = error.localizedDescription
                inventory = ContainerInventory()
            }
            let info = await (status, login)
            guard request == refreshID, target == activeTarget else { return }
            self.status = info.0
            self.remoteDockerStatus = nil
            logins = info.1

        case .remote(let machineID):
            if RemoteAgents.status(for: machineID) == nil {
                try? await RemoteAgents.refreshMachine(machineID)
            }
            let remote = remoteLifecycleFactory(machineID)
            let remoteStatus = try? await remote.rawStatus()
            do {
                let snapshot = try await remote.inventory()
                guard request == refreshID, target == activeTarget else { return }
                inventory = snapshot
                runtimeError = nil
            } catch {
                guard request == refreshID, target == activeTarget else { return }
                runtimeError = remoteStatus?.error ?? error.localizedDescription
                inventory = ContainerInventory()
            }
            guard request == refreshID, target == activeTarget else { return }
            self.remoteDockerStatus = remoteStatus
            self.status = remoteStatus.map(RemoteDockerLifecycle.mapStatus)
            self.logins = nil
        }
    }

    func systemAction(_ title: String, retry: ContainerAction? = nil,
                      operation: @escaping @MainActor () async throws -> Void) {
        guard active == nil else { return }
        sheet = nil
        notice = nil
        active = title
        Task {
            do {
                try await operation()
                await refresh()
                active = nil
                if let retry { perform(retry) }
                else { notice = title + " completed" }
            } catch {
                await refresh()
                active = nil
                failure = error.localizedDescription
            }
        }
    }

    func perform(_ action: ContainerAction) {
        guard active == nil, canMutate else { return }
        let activeLifecycle = lifecycle
        sheet = nil
        notice = nil
        active = action.title
        Task {
            do {
                try await activeLifecycle.perform(action)
                await refresh()
                switch action {
                case .removeImage(let image): removeFromInspector(.local(image.reference))
                case .delete(let item): removeFromInspector(.container(item.id))
                case .deleteVolume(let volume): removeFromInspector(.volume(volume.name))
                case .createVolume(let name):
                    inspect(.volume(name))
                case .run(_, let name, _), .recreate(_, _, let name):
                    inspect(.container(name))
                default: break
                }
                notice = action.title + " completed"
            } catch {
                await refresh()
                deniedTransfer = error is ContainerRegistryDenied && action.transferTarget != nil ? action : nil
                failure = error.localizedDescription
            }
            active = nil
        }
    }
}

struct ContainersWindow: View {
    static let id = "containers-window"

    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case discover = "Discover"
        case images = "Local Images"
        case running = "Running"
        case stopped = "Stopped"
        case volumes = "Volumes"
        case registries = "Registries"
        case runtime = "Runtime"
        var id: Self { self }
        var icon: String {
            switch self {
            case .overview: "chart.xyaxis.line"
            case .discover: "globe"
            case .images: "square.stack.3d.up"
            case .running: "play.circle"
            case .stopped: "stop.circle"
            case .volumes: "externaldrive"
            case .registries: "server.rack"
            case .runtime: "cpu"
            }
        }
    }

    @State var model = ContainersModel()
    @State var section: Section = .discover
    @State private var preferredInspectorWidth: CGFloat = 440
    @GestureState private var resizeTranslation: CGFloat = 0

    private struct MonitoringKey: Equatable {
        let active: Bool
        let target: RemoteRuntimeTarget
    }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $section) {
                // Keep tags on the list rows so SwiftUI can resolve each selection.
                entry(.overview).themedListRow(Section.overview, selection: section)
                SwiftUI.Section("Images") {
                    entry(.discover).themedListRow(Section.discover, selection: section)
                    entry(.images, title: model.isRemote ? "Images" : Section.images.rawValue)
                        .badge(model.inventory.images.count)
                        .themedListRow(Section.images, selection: section)
                }
                SwiftUI.Section("Containers") {
                    entry(.running)
                        .badge(model.inventory.containers.filter(\.running).count)
                        .themedListRow(Section.running, selection: section)
                    entry(.stopped)
                        .badge(model.inventory.containers.filter { !$0.running }.count)
                        .themedListRow(Section.stopped, selection: section)
                }
                SwiftUI.Section("System") {
                    entry(.volumes).badge(model.inventory.volumes.count).themedListRow(Section.volumes, selection: section)
                    if !model.isRemote {
                        entry(.registries).themedListRow(Section.registries, selection: section)
                    }
                    entry(.runtime).themedListRow(Section.runtime, selection: section)
                }
            }
            .foregroundStyle(ClaudeTheme.textPrimary, ClaudeTheme.textSecondary, ClaudeTheme.textTertiary)
            .scrollContentBackground(.hidden)
            .background(ClaudeTheme.sidebarBackground)
            .navigationTitle("Containers")
            .navigationSplitViewColumnWidth(min: 175, ideal: 205, max: 260)
            .safeAreaInset(edge: .top, spacing: 0) {
                if !RemoteAgents.machines.isEmpty || model.isRemote {
                    VStack(spacing: 0) {
                        RemoteRuntimeTargetPicker(
                            selection: model.target,
                            localSubtitle: "Apple container",
                            remoteSubtitle: "Docker",
                            disabled: model.active != nil
                        ) { next in
                            model.selectTarget(next)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        ClaudeThemeDivider()
                    }
                    .background(ClaudeTheme.sidebarBackground)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button { section = .runtime } label: {
                    let version = model.status?.server?.version ?? model.status?.client?.version ?? "ready"
                    Label(model.loading ? "Refreshing…" : model.runtimeError == nil ? "\(model.runtimeTitle) \(version)" : "\(model.runtimeTitle) unavailable",
                      systemImage: "circle.fill")
                    .font(.caption).foregroundStyle(ClaudeTheme.textSecondary)
                    .labelStyle(RuntimeLabelStyle(ready: model.runtimeError == nil && !model.loading))
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
                    .help(model.runtimeError ?? "\(model.runtimeTitle) · \(model.targetName)")
                }.buttonStyle(.plain)
            }
        } detail: {
            GeometryReader { geometry in
                let available = geometry.size.width
                let width = inspectorWidth(preferredInspectorWidth, available: available)
                HStack(spacing: 0) {
                    content
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                    if let selection = model.selection {
                        ContainerInspector(selection: selection)
                            .frame(width: inspectorWidth(width - resizeTranslation, available: available))
                            .overlay(alignment: .leading) {
                                resizeHandle(width: width, available: available)
                            }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(ClaudeTheme.background)
            .navigationTitle(model.isRemote && section == .images ? "Images" : section.rawValue)
            .navigationSubtitle(model.isRemote ? "\(model.targetName) · Docker" : "")
            .toolbar {
                if model.inspectorPresented && section != .discover && section != .images && (!model.isRemote || model.canMutate) {
                    Button("Open Image Reference…", systemImage: "link.badge.plus") { model.sheet = .reference }
                        .help("Open Image Reference…")
                }
                if !model.isRemote {
                    Button("Manage Registries", systemImage: "person.crop.circle") {
                        section = .registries
                        model.inspectorPresented = false
                    }.help("Manage Registries")
                }
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .keyboardShortcut("r").disabled(model.loading)
            }
        }
        .disabled(model.active != nil)
        .onChange(of: section) { model.inspectorPresented = false }
        .onChange(of: model.target) { _, next in
            if next.isRemote && (section == .registries || section == .discover) {
                section = .overview
            }
        }
        .task { await model.refresh() }
        .task { await RemoteAgents.refresh() }
        .task(id: MonitoringKey(active: monitoring, target: model.target)) {
            if monitoring { await model.monitor.watch(model.lifecycle) }
        }
        .sheet(item: $model.sheet) { sheet in
            NavigationStack {
                Group {
                    switch sheet {
                    case .detail:
                        if let selection = model.selection {
                            ContainerInspector(selection: selection, expanded: true)
                        }
                    case .reference: ContainerReferenceSheet()
                    case .addRegistry: AddRegistrySheet()
                    case .login(let endpoint, let retry): RegistryLoginSheet(endpoint: endpoint, retry: retry)
                    case .update: ContainerUpdateSheet()
                    case .action(let action): ContainerActionSheet(action: action)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollContentBackground(.hidden)
                .background(ClaudeTheme.background)
                .navigationTitle(sheet.isDetail ? model.selection?.page.title ?? sheet.id : sheet.id)
                .toolbar {
                    if case .detail = sheet {
                        if model.path.count > 1 {
                            ToolbarItem(placement: .navigation) {
                                Button("Back", systemImage: "chevron.left") { model.back() }
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { model.sheet = nil }
                        }
                    } else {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { model.sheet = nil }.disabled(model.updating)
                        }
                    }
                }
            }
            .frame(width: sheet.isDetail ? 850 : 650, height: sheet.height)
            .appThemeForeground()
            .interactiveDismissDisabled(model.updating)
        }
        .overlay(alignment: .bottom) {
            if let title = model.active ?? model.notice {
                HStack {
                    if model.active != nil { ProgressView().controlSize(.small) }
                    else { Image(systemName: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess) }
                    Text(title)
                }
                .padding().glassEffect().padding()
                .task(id: model.notice) {
                    guard model.notice != nil else { return }
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { model.notice = nil }
                }
            }
        }
        .alert("Container Action Failed", isPresented: Binding(get: { model.failure != nil },
            set: { if !$0 { model.failure = nil } })) {
            if let action = model.deniedTransfer, let host = action.transferTarget?.host,
               let endpoint = RegistryEndpoint(host) {
                Button("Sign In and Retry…") {
                    model.deniedTransfer = nil
                    model.sheet = .login(endpoint, retry: action)
                }
            }
            Button("OK", role: .cancel) { model.failure = nil; model.deniedTransfer = nil }
        } message: { Text(model.failure ?? "") }
        .environment(model)
    }

    @ViewBuilder private var content: some View {
        if section == .discover {
            ContainerCatalogView()
        } else if section == .registries {
            ContainerRegistriesView()
        } else if section == .runtime {
            ContainerSystemView()
        } else if let error = model.runtimeError {
            ContentUnavailableView {
                Label(model.isRemote ? "Docker Unavailable on \(model.targetName)" : "Runtime Unavailable", systemImage: "cube.transparent")
            } description: {
                Text(error)
            } actions: {
                Button("Runtime Details") { section = .runtime }
                Button("Retry") { Task { await model.refresh() } }
                if !model.isRemote {
                    Link("Apple Container", destination: URL(string: "https://github.com/apple/container#get-started")!)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.loading && model.inventory.images.isEmpty && model.inventory.containers.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if section == .overview {
            ContainersOverview(section: $section)
        } else {
            ContainerLibraryView(section: section)
        }
    }

    private func inspectorWidth(_ proposed: CGFloat, available: CGFloat) -> CGFloat {
        // Reserve a Docker Hub card (290 points) and its horizontal padding.
        let maximum = min(680, max(340, available - 330))
        return min(maximum, max(380, proposed))
    }

    private func resizeHandle(width: CGFloat, available: CGFloat) -> some View {
        Rectangle()
            .fill(.separator)
            .frame(width: 1)
            .frame(width: 8)
            .contentShape(Rectangle())
            .offset(x: -4)
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($resizeTranslation) { value, translation, _ in
                        translation = value.translation.width
                    }
                    .onEnded { value in
                        preferredInspectorWidth = inspectorWidth(width - value.translation.width, available: available)
                    }
            )
    }

    private var monitoring: Bool {
        if section == .overview || section == .running {
            return model.inventory.containers.contains(where: \.running)
        }
        guard case .container(let id, _) = model.selection?.page else { return false }
        return model.inventory.containers.contains { $0.id == id && $0.running }
    }

    private func entry(_ item: Section, title: String? = nil) -> some View {
        Label(title ?? item.rawValue, systemImage: item.icon)
    }

    private struct RuntimeLabelStyle: LabelStyle {
        let ready: Bool
        func makeBody(configuration: Configuration) -> some View {
            HStack {
                configuration.icon.foregroundStyle(ready ? ClaudeTheme.statusSuccess : ClaudeTheme.textSecondary)
                configuration.title
            }
        }
    }
}

struct ContainerReferenceSheet: View {
    @Environment(ContainersModel.self) private var model
    @State private var input = ""
    private var reference: ContainerImageReference? { ContainerImageReference(input) }

    var body: some View {
        Form {
            Section {
                RegistryImageField(title: "Image", input: $input)
                if let reference {
                    Text(reference.id).font(.body.monospaced()).textSelection(.enabled)
                } else if input.hasSuffix("/"), RegistryEndpoint(String(input.dropLast())) != nil {
                    Text("Enter the repository after the registry host.").foregroundStyle(ClaudeTheme.textSecondary)
                } else if !input.isEmpty {
                    Text("Enter a repository with an optional tag or SHA-256 digest, without a URL scheme.").foregroundStyle(ClaudeTheme.statusError)
                }
            } header: { Label("Registry reference", systemImage: "shippingbox") } footer: {
                Text("Use a Docker Hub name or a registry host and repository. The default tag is latest. Pull uses Apple container’s saved registry login.")
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("View Image") {
                    if let reference {
                        model.sheet = nil
                        model.inspect(.online(reference))
                    }
                }.disabled(reference == nil)
            }
        }
    }
}
