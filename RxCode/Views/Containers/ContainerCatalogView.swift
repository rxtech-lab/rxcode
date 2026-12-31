import RxCodeChatKit
import RxCodeCore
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
            ContainerHeading(icon: "globe", title: "Docker Hub", subtitle: query.isEmpty ? "Official images" : "Search results") {
                ContainerSearch(prompt: "Search Docker Hub", query: $query)
                    .frame(minWidth: 170, maxWidth: 300)
                ViewThatFits(in: .horizontal) {
                    openReference.fixedSize()
                    openReference.labelStyle(.iconOnly).help("Open Reference…")
                }
            }
            ClaudeThemeDivider()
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
                            Button { model.inspect(.online(repo.reference)) } label: {
                                card(repo)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Browse Tags", systemImage: "tag") { model.inspect(.tags(repo.reference)) }
                                if model.canMutate {
                                    Button("Pull…", systemImage: "arrow.down.circle") { model.sheet = .action(.pull(repo.reference)) }
                                }
                                ContainerCopy(label: "Copy Reference", value: repo.reference.id)
                            }
                        }
                    }
                    .padding(20)
                    if let error {
                        HStack {
                            Text(error).foregroundStyle(ClaudeTheme.textSecondary)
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

    private var openReference: some View {
        Button("Open Reference…", systemImage: "link") { model.sheet = .reference }
            .buttonStyle(.borderedProminent)
    }

    private struct Request: Equatable {
        let query: String
        let page: Int
        let retry, refresh: UUID
    }

    private func card(_ item: CatalogRepository) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ContainerSymbol(icon: "shippingbox.fill")
                Text(item.reference.repository).font(.headline).lineLimit(1).truncationMode(.middle)
                if item.reference.repository.hasPrefix("library/") {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(ClaudeTheme.accent).help("Docker Official Image")
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(ClaudeTheme.textTertiary)
            }
            Text(item.summary).foregroundStyle(ClaudeTheme.textSecondary).lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 14) {
                Label(item.pulls.formatted(.number.notation(.compactName)), systemImage: "arrow.down.to.line")
                Label(item.stars.formatted(.number.notation(.compactName)), systemImage: "star")
                Spacer()
                if model.inventory.images.contains(where: { $0.reference.title == item.reference.title }) {
                    Label("Local", systemImage: "checkmark.circle.fill").foregroundStyle(ClaudeTheme.statusSuccess)
                }
            }.font(.caption).lineLimit(1).foregroundStyle(ClaudeTheme.textSecondary)
        }
        .padding(16)
        .claudeCard()
        .overlay {
            if model.selection?.page.matches(.online(item.reference)) == true {
                RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium)
                    .strokeBorder(ClaudeTheme.accent, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
    }
}

struct ContainerRepositoryView: View {
    @Environment(ContainersModel.self) private var model
    let initial: ContainerImageReference
    @Bindable var inspection: ContainerInspection
    @State private var readme: String?
    @State private var tags: [String] = []
    @State private var page = 1
    @State private var more = false
    @State private var manifest: RegistryManifest?
    @State private var issue: String?
    @State private var loading = true
    @State private var loadingTags = true
    @State private var loadingReadme = true
    @State private var tagError: String?
    @State private var tagFilter = ""
    private var image: ContainerImageReference { inspection.tag ?? initial }
    private var local: LocalContainerImage? { model.inventory.image(for: image) }
    private var changed: Bool { manifest.map { local?.hasUpdate($0) == true } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            ContainerHeading(icon: "shippingbox", title: image.repository, subtitle: image.host) {
                if local != nil {
                    Button("View Local", systemImage: "internaldrive") { model.inspect(.local(image), related: true) }
                        .labelStyle(.iconOnly).help("View Local Image")
                }
                if model.canMutate {
                    Button(changed ? "Update…" : local == nil ? "Pull Image…" : "Pull Again…",
                           systemImage: "arrow.down.circle") {
                        model.sheet = .action(.pull(image))
                    }.buttonStyle(.borderedProminent)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Menu {
                        ForEach(tags, id: \.self) { tag in Button(tag) { select(tag) } }
                        Divider()
                        Button("Browse Tags…") { inspection.showTags = true }
                    } label: {
                        Label(image.version, systemImage: "tag").lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: 240, alignment: .leading)
                    if changed {
                        Label("Update available", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(ClaudeTheme.statusWarning)
                    } else if local != nil {
                        Label("Downloaded", systemImage: "checkmark.circle").foregroundStyle(ClaudeTheme.statusSuccess)
                    }
                    Spacer()
                    if loading { ProgressView().controlSize(.small) }
                }
                if let digest = manifest?.digest {
                    LabeledContent("Digest") {
                        Text(digest).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            .help(digest).textSelection(.enabled)
                    }
                }
                if let platforms = manifest?.platforms, !platforms.isEmpty {
                    LabeledContent("Platforms", value: platforms.joined(separator: " · ")).font(.callout)
                        .lineLimit(2).help(platforms.joined(separator: " · "))
                }
                if let issue {
                    Text(issue).foregroundStyle(ClaudeTheme.textSecondary).font(.callout)
                }
            }.padding([.horizontal, .bottom], 20)
            Picker("Repository", selection: $inspection.showTags) {
                Text("README").tag(false)
                Text("Tags").tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 230).padding(.bottom)
            ClaudeThemeDivider()
            if inspection.showTags { tagList }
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
        inspection.tag = initial.tagged(tag)
        manifest = nil
    }

    private var tagList: some View {
        List {
            ContainerSearch(prompt: "Filter loaded tags", query: $tagFilter)
            ForEach(tags.filter { tagFilter.isEmpty || $0.localizedCaseInsensitiveContains(tagFilter) }, id: \.self) { tag in
                Button { select(tag) } label: {
                    HStack {
                        Label(tag, systemImage: "tag")
                        Spacer()
                        if let ref = initial.tagged(tag), model.inventory.image(for: ref) != nil {
                            ContainerBadge(text: "Local", color: ClaudeTheme.statusSuccess)
                        }
                        if tag == image.version { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }.contentShape(Rectangle()).padding(.vertical, 5)
                }.buttonStyle(.plain)
                .contextMenu {
                    if let ref = initial.tagged(tag) {
                        if model.canMutate {
                            Button("Pull…") { model.sheet = .action(.pull(ref)) }
                        }
                        ContainerCopy(label: "Copy Reference", value: ref.id)
                    }
                }
            }
            if loadingTags { ProgressView() }
            else if let tagError { Text(tagError).foregroundStyle(ClaudeTheme.textSecondary) }
            else if more { Button("Load More Tags") { page += 1 } }
            else if tags.isEmpty { Text("No tags listed. Open an exact reference to pull a version.") }
        }
    }
}
