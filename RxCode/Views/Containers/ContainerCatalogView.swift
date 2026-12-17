import RxCodeChatKit
import SwiftUI

struct ContainerCatalogView: View {
    @Environment(ContainersModel.self) private var model
    @State private var query = ""
    @State private var repositories: [CatalogRepository] = []
    @State private var page = 1
    @State private var more = false
    @State private var loading = true
    @State private var error: String?
    @State private var retry = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search Docker Hub", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain)
                    }
                }
                .padding(9).background(.quaternary.opacity(0.55), in: .rect(cornerRadius: 10))
                Button("Open Reference…", systemImage: "link") { model.sheet = .reference }
                    .controlSize(.large)
            }.padding(20)
            if repositories.isEmpty, let error {
                ContentUnavailableView {
                    Label("Couldn’t Load Images", systemImage: "wifi.exclamationmark")
                } description: { Text(error) } actions: {
                    Button("Retry") { retry = UUID() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if repositories.isEmpty && loading {
                ProgressView("Loading images…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if repositories.isEmpty && error == nil {
                ContentUnavailableView.search(text: query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 14)], spacing: 14) {
                        ForEach(repositories) { repo in
                            NavigationLink(value: ContainersModel.Page.online(repo.reference)) {
                                card(repo)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    if let error {
                        HStack {
                            Text(error).foregroundStyle(.secondary)
                            Button("Retry") { retry = UUID() }
                        }.padding()
                    } else if loading {
                        ProgressView().padding()
                    } else if more {
                        Button("Load More") { page += 1 }.padding()
                    }
                }.id(query)
            }
        }
        .navigationSubtitle(query.isEmpty ? "Docker Hub · Official images" : "Docker Hub · Search results")
        .onChange(of: query) { page = 1 }
        .onChange(of: model.refreshID) { page = 1 }
        .task(id: Request(query: query, page: page, retry: retry, refresh: model.refreshID)) {
            loading = true
            error = nil
            if page == 1 { repositories = [] }
            defer { if !Task.isCancelled { loading = false } }
            do {
                if !query.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
                let result = try await model.registry.browse(query: query.trimmingCharacters(in: .whitespaces), page: page)
                try Task.checkCancellation()
                var seen = Set(repositories.map(\.id))
                repositories += result.items.filter { seen.insert($0.id).inserted }
                more = result.more
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private struct Request: Equatable {
        let query: String
        let page: Int
        let retry, refresh: UUID
    }

    private func card(_ item: CatalogRepository) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "shippingbox.fill").font(.title2).foregroundStyle(.tint)
                Text(item.reference.repository).font(.headline).lineLimit(1).truncationMode(.middle)
                if item.reference.repository.hasPrefix("library/") {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.blue).help("Docker Official Image")
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            Text(item.summary).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 14) {
                Label(item.pulls.formatted(.number.notation(.compactName)), systemImage: "arrow.down.to.line")
                Label(item.stars.formatted(.number.notation(.compactName)), systemImage: "star")
                Spacer()
                if model.inventory.images.contains(where: { $0.reference.title == item.reference.title }) {
                    Label("Local", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.background.secondary, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
        .contentShape(Rectangle())
    }
}

struct ContainerRepositoryView: View {
    @Environment(ContainersModel.self) private var model
    let initial: ContainerImageReference
    @State private var selection: ContainerImageReference?
    @State private var readme: String?
    @State private var tags: [String] = []
    @State private var page = 1
    @State private var more = false
    @State private var tab = "README"
    @State private var manifest: RegistryManifest?
    @State private var issue: String?
    @State private var loading = true
    @State private var loadingTags = true
    @State private var loadingReadme = true
    @State private var tagError: String?
    @State private var tagFilter = ""
    private var image: ContainerImageReference { selection ?? initial }
    private var local: LocalContainerImage? { model.inventory.image(for: image) }
    private var changed: Bool { manifest.map { local?.hasUpdate($0) == true } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label(image.repository, systemImage: "shippingbox").font(.title2.bold())
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if local != nil {
                        NavigationLink("View Local", value: ContainersModel.Page.local(image))
                    }
                    Button(changed ? "Update…" : local == nil ? "Pull Image…" : "Pull Again…",
                           systemImage: "arrow.down.circle") {
                        model.sheet = .action(.pull(image))
                    }.buttonStyle(.borderedProminent)
                }
                HStack {
                    Menu {
                        ForEach(tags, id: \.self) { tag in Button(tag) { select(tag) } }
                        Divider()
                        Button("Browse Tags…") { tab = "Tags" }
                    } label: {
                        Label(image.version, systemImage: "tag").lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: 240, alignment: .leading)
                    if changed {
                        Label("Update available", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                    } else if local != nil {
                        Label("Downloaded", systemImage: "checkmark.circle").foregroundStyle(.green)
                    }
                    Spacer()
                    if loading { ProgressView().controlSize(.small) }
                }
                if let digest = manifest?.digest {
                    LabeledContent("Digest") { Text(digest).font(.caption.monospaced()).textSelection(.enabled) }
                }
                if let platforms = manifest?.platforms, !platforms.isEmpty {
                    LabeledContent("Platforms", value: platforms.joined(separator: " · ")).font(.callout)
                }
                if let issue {
                    Text(issue).foregroundStyle(.secondary).font(.callout)
                }
            }.padding(20)
            Picker("Repository", selection: $tab) {
                Text("README").tag("README")
                Text("Tags").tag("Tags")
            }.pickerStyle(.segmented).labelsHidden().frame(width: 230).padding(.bottom)
            Divider()
            if tab == "Tags" { tagList }
            else if loadingReadme { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let readme, !readme.isEmpty {
                ScrollView {
                    MarkdownContentView(text: readme).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(22)
                }
            } else {
                ContentUnavailableView("README Unavailable", systemImage: "doc.text",
                    description: Text("Use Tags or open an exact image reference."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(initial.host)
        .onChange(of: model.refreshID) { page = 1 }
        .task(id: model.refreshID) {
            let document = try? await model.registry.readme(initial)
            if !Task.isCancelled { readme = document; loadingReadme = false }
        }
        .task(id: "\(page)-\(model.refreshID)") {
            loadingTags = true
            tagError = nil
            defer { if !Task.isCancelled { loadingTags = false } }
            do {
                let result = try await model.registry.tags(initial, page: page)
                try Task.checkCancellation()
                if page == 1 { tags = [] }
                var seen = Set(tags)
                tags += result.items.filter { seen.insert($0).inserted }
                more = result.more
            } catch { if !Task.isCancelled { tagError = error.localizedDescription } }
        }
        .task(id: "\(image.id)-\(model.refreshID)") {
            manifest = nil
            issue = nil
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                let value = try await model.registry.manifest(image)
                try Task.checkCancellation()
                manifest = value
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }

    private func select(_ tag: String) {
        selection = initial.tagged(tag)
        manifest = nil
    }

    private var tagList: some View {
        List {
            TextField("Filter loaded tags", text: $tagFilter)
            ForEach(tags.filter { tagFilter.isEmpty || $0.localizedCaseInsensitiveContains(tagFilter) }, id: \.self) { tag in
                Button { select(tag) } label: {
                    HStack {
                        Label(tag, systemImage: "tag")
                        Spacer()
                        if tag == image.version { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }.contentShape(Rectangle()).padding(.vertical, 5)
                }.buttonStyle(.plain)
            }
            if loadingTags { ProgressView() }
            else if let tagError { Text(tagError).foregroundStyle(.secondary) }
            else if more { Button("Load More Tags") { page += 1 } }
            else if tags.isEmpty { Text("No tags listed. Open an exact reference to pull a version.") }
        }
    }
}
