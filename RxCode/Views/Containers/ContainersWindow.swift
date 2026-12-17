import SwiftUI

@MainActor @Observable
final class ContainersModel {
    enum Page: Hashable {
        case online(ContainerImageReference)
        case local(ContainerImageReference)
        case container(String)
    }

    enum Sheet: Identifiable {
        case reference
        case action(ContainerAction)
        var id: String {
            switch self {
            case .reference: "Image Reference"
            case .action(let action): action.title
            }
        }

        var height: CGFloat {
            if case .action(.recreate) = self { return 570 }
            return 420
        }
    }

    let registry: any ContainerRegistry
    let lifecycle: any ContainerLifecycle
    var inventory = ContainerInventory()
    var path: [Page] = []
    var sheet: Sheet?
    var loading = false
    var runtimeError: String?
    var active: String?
    var notice: String?
    var failure: String?
    var refreshID = UUID()

    init(registry: any ContainerRegistry = OnlineContainerRegistry(),
         lifecycle: any ContainerLifecycle = AppleContainerLifecycle()) {
        self.registry = registry
        self.lifecycle = lifecycle
    }

    func refresh() async {
        let request = UUID()
        refreshID = request
        loading = true
        defer { if request == refreshID { loading = false } }
        do {
            let snapshot = try await lifecycle.inventory()
            guard request == refreshID else { return }
            inventory = snapshot
            runtimeError = nil
        } catch {
            guard request == refreshID else { return }
            runtimeError = error.localizedDescription
            inventory = ContainerInventory()
        }
    }

    func perform(_ action: ContainerAction) {
        guard active == nil else { return }
        sheet = nil
        notice = nil
        active = action.title
        Task {
            do {
                try await lifecycle.perform(action)
                await refresh()
                switch action {
                case .removeImage, .delete:
                    if !path.isEmpty { path.removeLast() }
                case .run(_, let name), .recreate(_, _, let name):
                    path.append(.container(name))
                default: break
                }
                notice = action.title + " completed"
            } catch {
                failure = error.localizedDescription
                await refresh()
            }
            active = nil
        }
    }
}

struct ContainersWindow: View {
    static let id = "containers-window"

    enum Section: String, CaseIterable, Identifiable {
        case discover = "Discover"
        case images = "Local Images"
        case running = "Running"
        case stopped = "Stopped"
        var id: Self { self }
        var icon: String {
            switch self {
            case .discover: "globe"
            case .images: "square.stack.3d.up"
            case .running: "play.circle"
            case .stopped: "stop.circle"
            }
        }
    }

    @State var model = ContainersModel()
    @State var section: Section = .discover

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $section) {
                SwiftUI.Section("Images") {
                    entry(.discover)
                    entry(.images).badge(model.inventory.images.count)
                }
                SwiftUI.Section("Containers") {
                    entry(.running).badge(model.inventory.containers.filter(\.running).count)
                    entry(.stopped).badge(model.inventory.containers.filter { !$0.running }.count)
                }
            }
            .navigationTitle("Containers")
            .navigationSplitViewColumnWidth(min: 175, ideal: 205, max: 260)
            .safeAreaInset(edge: .bottom) {
                Label(model.loading ? "Refreshing…" : model.runtimeError == nil ? "Runtime ready" : "Runtime unavailable",
                      systemImage: "circle.fill")
                    .font(.caption).foregroundStyle(.secondary)
                    .labelStyle(RuntimeLabelStyle(ready: model.runtimeError == nil && !model.loading))
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
                    .help(model.runtimeError ?? "Apple container")
            }
        } detail: {
            NavigationStack(path: $model.path) {
                Group {
                    if section == .discover {
                        ContainerCatalogView()
                    } else if let error = model.runtimeError {
                        ContentUnavailableView {
                            Label("Runtime Unavailable", systemImage: "cube.transparent")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Retry") { Task { await model.refresh() } }
                            Link("Apple Container", destination: URL(string: "https://github.com/apple/container#get-started")!)
                        }
                    } else if model.loading && model.inventory.images.isEmpty && model.inventory.containers.isEmpty {
                        ProgressView()
                    } else {
                        ContainerLibraryView(section: section)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(section.rawValue)
                .navigationDestination(for: ContainersModel.Page.self) { page in
                    switch page {
                    case .online(let reference): ContainerRepositoryView(initial: reference)
                    case .local(let reference): LocalImageDetail(reference: reference)
                    case .container(let id): ContainerDetail(id: id)
                    }
                }
            }
            .toolbar {
                if section != .discover || !model.path.isEmpty {
                    Button("Open Image Reference…", systemImage: "link.badge.plus") { model.sheet = .reference }
                        .help("Open Image Reference…")
                }
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .keyboardShortcut("r").disabled(model.loading)
            }
        }
        .disabled(model.active != nil)
        .onChange(of: section) { model.path = [] }
        .task { await model.refresh() }
        .sheet(item: $model.sheet) { sheet in
            NavigationStack {
                Group {
                    switch sheet {
                    case .reference: ContainerReferenceSheet()
                    case .action(let action): ContainerActionSheet(action: action)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(sheet.id)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { model.sheet = nil }
                    }
                }
            }
            .frame(width: 650, height: sheet.height)
        }
        .overlay(alignment: .bottom) {
            if let title = model.active ?? model.notice {
                HStack {
                    if model.active != nil { ProgressView().controlSize(.small) }
                    else { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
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
            Button("OK") { model.failure = nil }
        } message: { Text(model.failure ?? "") }
        .environment(model)
    }

    private func entry(_ item: Section) -> some View {
        Label(item.rawValue, systemImage: item.icon).tag(item)
    }

    private struct RuntimeLabelStyle: LabelStyle {
        let ready: Bool
        func makeBody(configuration: Configuration) -> some View {
            HStack {
                configuration.icon.foregroundStyle(ready ? Color.green : Color.secondary)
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
                TextField("Image", text: $input, prompt: Text("registry.example.com/team/app:stable"))
                if let reference {
                    Text(reference.id).font(.body.monospaced()).textSelection(.enabled)
                } else if !input.isEmpty {
                    Text("Enter a repository with an optional tag or SHA-256 digest, without a URL scheme.").foregroundStyle(.red)
                }
            } footer: {
                Text("Use a Docker Hub name or a registry host and repository. The default tag is latest. Pull uses Apple container’s saved registry login.")
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("View Image") {
                    if let reference {
                        model.sheet = nil
                        model.path.append(.online(reference))
                    }
                }.disabled(reference == nil)
            }
        }
    }
}
