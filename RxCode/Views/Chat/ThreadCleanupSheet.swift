import AppKit
import RxCodeCore
import SwiftUI

struct ThreadCleanupSheet: View {
    static let busyThreadMessage = "This thread is active. Try again when it finishes."

    typealias Item = ThreadTemporaryFiles.Item
    let items: [Item]
    let delete: ([Item]) async -> ThreadCleanupDeleteResult

    let close: () -> Void
    @State private var selected = Set<String>()
    @State private var sizes: [String: Int64] = [:]
    @State private var measured = Set<String>()
    @State private var presentationAnchor = NSView()
    @State private var confirming = false
    @State private var deleting = false
    @State private var busyMessage: String?

    private var selection: [Item] { items.filter { selected.contains($0.id) } }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("Select the temporary files and folders you want to permanently delete.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(20)
                Divider()
                List(items) { item in
                    row(item).padding(.vertical, 5)
                }
                .listStyle(.inset)
                Divider()
                if let busyMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(busyMessage)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.1))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("thread-cleanup-busy-message")
                    Divider()
                }
                HStack(spacing: 12) {
                    Button("Select All") {
                        selected = Set(items.map(\.id))
                    }
                    .keyboardShortcut("a", modifiers: .command)
                    .disabled(selected.count == items.count)
                    Text(selected.isEmpty ? "No items selected" : "\(selected.count) selected")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !selected.isEmpty, selected.allSatisfy({ sizes[$0] != nil }) {
                        Text(bytes(selected.reduce(0) { $0 + (sizes[$1] ?? 0) }))
                            .monospacedDigit().bold()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Temporary Files")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: close).disabled(deleting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Delete Permanently…", action: confirmDeletion)
                        .disabled(selected.isEmpty || confirming || deleting)
                }
            }
            .disabled(deleting)
            .overlay {
                if deleting {
                    ProgressView("Deleting temporary files…")
                        .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .frame(width: 590, height: 420)
        .background(PresentationAnchor(view: presentationAnchor))
        .interactiveDismissDisabled(deleting)
        .task {
            for item in items {
                guard !Task.isCancelled else { return }
                sizes[item.id] = await item.allocatedBytes()
                measured.insert(item.id)
            }
        }
    }

    private struct PresentationAnchor: NSViewRepresentable {
        let view: NSView

        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    private func row(_ item: Item) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { selected.contains(item.id) }, set: { value in
                if value { selected.insert(item.id) } else { selected.remove(item.id) }
            })) {
                Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                    .foregroundStyle(.blue).font(.title2)
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel(item.url.lastPathComponent)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(item.isManaged ? "Thread workspace" : "Referenced in /tmp")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(sizes[item.id].map(bytes) ?? (measured.contains(item.id) ? "Unknown" : "Calculating…"))
                .monospacedDigit().foregroundStyle(.secondary)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Reveal in Finder")
            .accessibilityLabel("Reveal in Finder")
        }
        .help(item.url.path)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func confirmDeletion() {
        let requested = selection
        guard let window = presentationAnchor.window, !requested.isEmpty, !confirming, !deleting else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Permanently delete selected items?")
        alert.informativeText = String(localized: "This deletes all contents of selected folders, including any files shared with other threads. This cannot be undone.")
        alert.addButton(withTitle: String(localized: "Delete Permanently")).hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"

        confirming = true
        Task {
            let response = await present(alert, in: window)
            confirming = false
            guard response == .alertFirstButtonReturn else { return }
            await deleteSelection(requested, in: window)
        }
    }

    private func present(_ alert: NSAlert, in window: NSWindow) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                // Hide the native alert before releasing the SwiftUI sheet beneath it.
                alert.window.orderOut(nil)
                continuation.resume(returning: response)
            }
        }
    }

    private func deleteSelection(_ requested: [Item], in window: NSWindow) async {
        busyMessage = nil
        deleting = true
        let result = await delete(requested)
        deleting = false
        switch result {
        case .threadBusy:
            busyMessage = Self.busyThreadMessage
        case .threadChanged:
            closeReview(in: window)
        case .deleted(let deleted):
            let failed = requested.filter { !deleted.contains($0) }
            if !failed.isEmpty, presentationAnchor.window === window {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Some items could not be deleted")
                alert.informativeText = String(localized: "These items changed, are in use, or are inaccessible.")
                    + "\n" + failed.map(\.url.lastPathComponent).joined(separator: "\n")
                alert.addButton(withTitle: String(localized: "Done"))
                _ = await present(alert, in: window)
            }
            closeReview(in: window)
        }
    }

    private func closeReview(in window: NSWindow) {
        // End the native sheet after the confirmation returns. SwiftUI can
        // leave it attached when the cleanup update removes the banner.
        window.sheetParent?.endSheet(window)
        close()
    }
}
