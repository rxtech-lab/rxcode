import RxCodeCore
import SwiftUI

struct StudioCacheTab: View {
    let model: StudioServicesModel
    @State private var phase = ""
    @State private var issue = ""
    @State private var logs = ""
    @State private var damaged = false
    @State private var downloadID: UUID?
    @State private var search = ""
    @State private var entries: [Entry] = []
    @State private var cursor = "0"
    @State private var scanning = false
    @State private var busy = false
    @State private var notice = ""
    @State private var draft: CacheDraft?
    @State private var confirmation: String?

    private struct Entry: Identifiable {
        var id: String
        var type: String
        var expires: Date?

        init?(_ row: [String: Any]) {
            guard let key = row["key"] as? String, let type = row["type"] as? String,
                  let ttl = row["ttl"] as? Int else { return nil }
            self.id = key
            self.type = type
            self.expires = ttl >= 0 ? Date().addingTimeInterval(Double(ttl) / 1000) : nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !notice.isEmpty {
                Text(notice).foregroundStyle(.orange).font(.callout).padding(10)
            }
            switch phase {
            case "ready": browser
            case "downloadFailed", "startFailed": recovery
            default: progress
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().glassEffect() } }
        .task {
            while !Task.isCancelled {
                await checkStatus()
                try? await Task.sleep(for: phase == "installing" || phase == "starting" ? .milliseconds(300) : .seconds(2))
            }
        }
        .task(id: "\(phase)-\(model.revision)-\(search)") {
            guard phase == "ready" else { return }
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
            await scan()
        }
        .sheet(item: $draft) { draft in CacheEditor(model: model, draft: draft) }
        .alert(phase == "ready" ? "Clear Cache?" : "Reset Cache Data?", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { version in
            Button(phase == "ready" ? "Clear Cache" : "Reset Cache Data", role: .destructive) {
                action(phase == "ready" ? "cache.clear" : "cache.reset", version: version)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(phase == "ready"
                 ? "All keys for this plan will be removed. Its cache will be empty."
                 : "Damaged cache files for this plan will be deleted. The server will start with an empty cache.")
        }
    }

    private var progress: some View {
        VStack(spacing: 12) {
            if phase == "installing" {
                let item = DownloadCenter.shared.items.first { $0.id == downloadID }
                Text(item?.phase == .installing ? "Verifying and installing Valkey…" : "Downloading Valkey…").font(.headline)
                if let fraction = item?.fraction {
                    ProgressView(value: fraction).frame(maxWidth: 240)
                    Text(fraction.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                } else {
                    ProgressView()
                }
                Button("Cancel Download", role: .cancel) { action("cache.cancel") }
            } else {
                ProgressView("Starting cache…")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var recovery: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Label(phase == "downloadFailed" ? "Download failed" : "Cache unavailable", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text(issue).textSelection(.enabled)
                if !logs.isEmpty {
                    Text("Recent server log").font(.subheadline.bold())
                    Text(logs).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                Button(phase == "downloadFailed" ? "Retry Download" : "Retry Start") { action("cache.start") }
                    .buttonStyle(.borderedProminent)
                chooseButton
                Button("Disable Cache") { action("disable") }
                if damaged {
                    Button("Reset Cache Data…", role: .destructive) { confirmation = model.version("cache") }
                }
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var chooseButton: some View {
        Button("Choose Local Executable…") {
            let panel = NSOpenPanel()
            panel.message = "Select a trusted valkey-server or redis-server executable (version 7 or later)."
            panel.prompt = "Use Executable"
            let version = model.version("cache")
            panel.begin { result in
                if result == .OK, let url = panel.url { action("cache.choose", ["path": url.path], version: version) }
            }
        }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search keys", text: $search).textFieldStyle(.roundedBorder)
                Button("Add Key", systemImage: "plus") {
                    draft = CacheDraft(version: model.version("cache"))
                }
            }.padding(12)
            if entries.isEmpty && !scanning && cursor == "0" {
                ContentUnavailableView(search.isEmpty ? "No cache keys" : "No matching keys", systemImage: "key")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(entries) { entry in
                        Button {
                            inspect(entry.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.id).lineLimit(1).truncationMode(.middle)
                                    Text(entry.type).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let expires = entry.expires {
                                    TimelineView(.periodic(from: .now, by: 1)) { context in
                                        let seconds = Int(ceil(expires.timeIntervalSince(context.date)))
                                        Text(seconds > 0 ? "\(seconds)s left" : "Expired")
                                    }.monospacedDigit()
                                } else {
                                    Text("No expiry").foregroundStyle(.secondary)
                                }
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if cursor != "0" && !scanning {
                        Button("Load More") { Task { await scan(more: true) } }
                    }
                }.listStyle(.inset)
            }
            Divider()
            HStack {
                Label("Ready", systemImage: "circle.fill").foregroundStyle(.green).font(.caption)
                Spacer()
                Menu("Cache Options", systemImage: "ellipsis.circle") {
                    Button("Refresh") { Task { await scan() } }
                    chooseButton
                }.labelStyle(.iconOnly).menuIndicator(.hidden)
                Button("Clear Cache…", role: .destructive) { confirmation = model.version("cache") }
            }.padding(12)
        }
    }

    private func checkStatus() async {
        do {
            guard let status = try await model.call("cache.status") as? [String: Any] else { return }
            phase = status["phase"] as? String ?? ""
            logs = status["logs"] as? String ?? ""
            issue = status["error"] as? String ?? ""
            damaged = status["damaged"] as? Bool == true
            downloadID = (status["downloadID"] as? String).flatMap(UUID.init(uuidString:))
        } catch { notice = error.localizedDescription }
    }

    private func action(_ op: String, _ args: [String: Any] = [:], version: String? = nil) {
        let token = version ?? model.version("cache")
        busy = true
        notice = ""
        Task {
            defer { busy = false }
            do {
                if op == "disable" { try await model.disable("cache"); return }
                try await model.call(op, args, version: token) { notice = $0 }
                await checkStatus()
            } catch { notice = error.localizedDescription }
        }
    }

    private func inspect(_ key: String) {
        busy = true
        let token = model.version("cache")
        Task {
            defer { busy = false }
            do {
                guard let value = try await model.call("cache.get", ["key": key]) as? [String: Any] else {
                    notice = "This key expired or was removed."
                    await scan()
                    return
                }
                notice = ""
                draft = try CacheDraft(version: token, entry: value)
            } catch { notice = error.localizedDescription }
        }
    }

    private func scan(more: Bool = false) async {
        guard !Task.isCancelled else { return }
        let query = search
        var position = more ? cursor : "0"
        var result = more ? entries : []
        var seen = Set(result.map(\.id))
        scanning = true
        defer { scanning = false }
        do {
            repeat {
                guard let page = try await model.call("cache.scan", ["cursor": position, "search": query]) as? [String: Any],
                      let rows = page["entries"] as? [[String: Any]], let next = page["cursor"] as? String,
                      !Task.isCancelled, query == search else { return }
                for entry in rows.compactMap(Entry.init) where seen.insert(entry.id).inserted { result.append(entry) }
                position = next
            } while position != "0" && !query.isEmpty && result.count < 50
            entries = result.sorted { $0.id < $1.id }
            cursor = position
        } catch { notice = error.localizedDescription }
    }
}
