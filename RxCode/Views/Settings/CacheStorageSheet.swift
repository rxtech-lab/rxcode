import RxCodeCore
import SwiftUI

private struct ShowCacheStorageKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var showCacheStorage: (() -> Void)? {
        get { self[ShowCacheStorageKey.self] }
        set { self[ShowCacheStorageKey.self] = newValue }
    }
}

struct CacheStoragePresenter: ViewModifier {
    let workspaceManager: WorkspaceManager
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .focusedSceneValue(\.showCacheStorage) { isPresented = true }
            .sheet(isPresented: $isPresented) {
                CacheStorageSheet(workspaceManager: workspaceManager)
            }
    }
}

struct CacheStorageSheet: View {
    let workspaceManager: WorkspaceManager
    @Environment(\.dismiss) private var dismiss
    @State private var storage: StorageBreakdown?
    @State private var isClearing = false
    @State private var compression: Task<Void, Never>?
    @State private var progressLabel = ""
    @State private var fraction = 0.0
    @State private var confirmClear = false
    @State private var confirmCompression = false
    @State private var notice: Notice?

    private struct Notice: Identifiable {
        let title: String
        let message: String
        var id: String { title }
    }

    private var busy: Bool { isClearing || compression != nil }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Total occupied space").font(.headline)
                    Spacer()
                    Text(storage.map { formatBytes($0.totalBytes) } ?? "Calculating…")
                        .font(.title3.monospacedDigit())
                }
                VStack(spacing: 9) {
                    storageRow("Chats and session files", storage?.sessions)
                    storageRow("Attachments", storage?.attachments)
                    storageRow("Thread database", storage?.threadDatabase)
                    storageRow("Workspaces and task boards", storage?.workspaces)
                    storageRow("Diagnostics", storage?.diagnostics)
                    storageRow("Other app data", storage?.other)
                    storageRow("Clearable files and briefings", storage?.clearableFiles)
                }
                Spacer(minLength: 0)
                Divider()
                HStack(spacing: 20) {
                    description("Compress chats and tool calls in all workspaces. Remove verified duplicates and keep the full conversation.")
                    Button("Compress Threads…") { confirmCompression = true }
                        .confirmationDialog("Compress threads in all workspaces?", isPresented: $confirmCompression) {
                            Button("Compress Threads") { startCompression() }
                        } message: {
                            Text("Messages, tool inputs, results, and attachments are kept. An old copy is permanently removed only when its messages are preserved in another saved thread. This may take several minutes.")
                        }
                }
                Divider()
                HStack(spacing: 20) {
                    description("Clear briefings, summaries, search embeddings, icons, and compiled caches. Chats and attachments stay in RxCode.")
                    Button("Clear Cached Data…", role: .destructive) { confirmClear = true }
                        .confirmationDialog("Clear all cached data?", isPresented: $confirmClear) {
                            Button("Clear Cached Data", role: .destructive) { Task { await clear() } }
                        } message: {
                            Text("Briefings and other cached data will be removed from every workspace. The database may keep allocated space.")
                        }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle("Storage and Cache")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(busy)
                }
            }
            .disabled(busy)
            .overlay {
                if busy {
                    VStack(spacing: 14) {
                        if let compression {
                            ProgressView("Compressing threads…", value: fraction)
                            Text(progressLabel).font(.callout.monospacedDigit())
                            Button("Stop") { compression.cancel() }
                        } else {
                            ProgressView("Clearing cached data…")
                        }
                    }
                    .frame(width: 260)
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
        .frame(width: 540, height: 420)
        .interactiveDismissDisabled(busy)
        .task { await refreshSize() }
        .alert(item: $notice) { Alert(title: Text($0.title), message: Text($0.message)) }
    }

    private func description(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func storageRow(_ title: String, _ bytes: Int64?) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(bytes.map(formatBytes) ?? "—")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        bytes == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func refreshSize() async {
        storage = await CacheStorageService.shared.breakdown()
    }

    private func startCompression() {
        guard !busy else { return }
        fraction = 0
        progressLabel = "Checking workspaces…"
        compression = Task {
            do {
                let result = try await workspaceManager.compressThreads { workspace, done, count in
                    fraction = Double(done) / Double(max(count, 1))
                    progressLabel = "\(workspace) · \(done) of \(count)"
                }
                var detail = "Threads compressed: \(result.compressed)\nRedundant copies removed: \(result.removed)"
                if result.skipped > 0 {
                    detail += "\nSkipped: \(result.skipped) (in use, protected, or unreadable)"
                }
                notice = Notice(title: "Saved \(formatBytes(result.bytesSaved))", message: detail)
            } catch is CancellationError {
                notice = Notice(title: "Compression stopped", message: "Completed changes were kept.")
            } catch {
                notice = Notice(title: "Compression stopped", message: error.localizedDescription)
            }
            await refreshSize()
            compression = nil
        }
    }

    private func clear() async {
        isClearing = true
        do {
            try await workspaceManager.clearCachedData()
        } catch {
            notice = Notice(title: "Couldn’t clear cached data", message: error.localizedDescription)
        }
        await refreshSize()
        isClearing = false
    }
}
