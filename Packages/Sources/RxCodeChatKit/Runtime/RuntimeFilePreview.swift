import RuntimeProtocol
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
    import Quartz
#else
    import QuickLook
#endif

struct RuntimeFilePreview: View {
    let reference: RuntimeFileReference
    let machine: ExecutionMachine
    var directory = RuntimeDirectory.shared
    var request: RuntimeFileTransfer.Request?
    @Environment(\.dismiss) private var dismiss
    @State private var transfer: RuntimeFileTransfer?
    @State private var work: Task<Void, Never>?
    @State private var file: URL?
    @State private var source: RuntimeFileTransfer.Source?
    @State private var metadata: RuntimeFileMetadata?
    @State private var offset: Int64 = 0
    @State private var failure: String?
    @State private var editing = false
    @State private var saved = false
    @State private var exporting = false
    @State private var exported = false

    private var status: RuntimeStatus? { directory.statuses[machine.id] }
    private var allowed: Bool { machine.id == reference.machineID && status?.allows(.projects) == true }
    private var transport: RuntimeFileTransfer.Request {
        request ?? { [directory, machine] command in try await directory.request(command, on: machine) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !allowed {
                    ContentUnavailableView("Project access required", systemImage: "lock")
                } else if let file {
                    preview(file)
                } else if work == nil {
                    details
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(reference.name)
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                if let file, allowed {
                    if source?.editable == true, status?.allows(.modifyProjects) == true {
                        ToolbarItem { Button("Edit", systemImage: "pencil") { editing = true } }
                    }
                    #if os(iOS)
                    ToolbarItem { ShareLink(item: file) }
                    #endif
                    ToolbarItem {
                        #if os(macOS)
                            Button("Save As…", systemImage: "arrow.down.to.line") { exporting = true }
                        #else
                            Button("Save to Files", systemImage: "arrow.down.to.line") { exporting = true }
                        #endif
                    }
                }
            }
            .overlay {
                if work != nil, allowed {
                    VStack(spacing: 14) {
                        if let metadata {
                            if offset == metadata.size {
                                ProgressView("Verifying file…")
                            } else {
                                ProgressView(value: Double(offset), total: Double(metadata.size)) {
                                    Text("Downloading from \(machine.name)")
                                } currentValueLabel: {
                                    Text("\(size(offset)) of \(size(metadata.size))")
                                }
                            }
                        } else {
                            ProgressView("Loading file…")
                        }
                        Button("Cancel", role: .cancel) { cancel() }
                    }
                    .frame(maxWidth: 310)
                    .padding()
                } else if exported {
                    Label("File saved", systemImage: "checkmark.circle.fill")
                        .padding().glassEffect()
                }
            }
        }
        .runtimeSize()
        .sheet(isPresented: $editing, onDismiss: { if saved { dismiss() } }) {
            RuntimeFileEditor(machine: machine, workspace: reference.workspace, path: reference.directory,
                              original: reference.name, onSave: { saved = true })
        }
        .fileExporter(isPresented: $exporting, item: file.map(Export.init), defaultFilename: reference.name) { result in
            do {
                _ = try result.get()
                exported = true
            } catch { failure = error.localizedDescription }
        }
        .alert("Couldn’t save file", isPresented: .init(get: { file != nil && failure != nil },
                                                       set: { if !$0 { failure = nil } })) {
            Button("OK") {}
        } message: { Text(failure ?? "") }
        .sensoryFeedback(.selection, trigger: editing) { $1 }
        .sensoryFeedback(.success, trigger: exported) { $1 }
        .sensoryFeedback(.error, trigger: failure) { $1 != nil }
        .task(id: exported) {
            if exported {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { exported = false }
            }
        }
        .task(id: allowed) {
            guard allowed else { clear(); return }
            if transfer == nil { load() }
            // Observe permission changes even when opened from an idle file tree.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                _ = try? await transport(.status)
            }
        }
        .onDisappear { clear() }
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private var details: some View {
        ContentUnavailableView {
            Label(failure == nil ? reference.name : "File unavailable",
                  systemImage: failure == nil ? "doc" : "exclamationmark.triangle")
        } description: {
            if let failure {
                Text(failure)
                if status?.supports(.fileRanges) != true {
                    Text("This runtime supports files up to 2 MB. Update it to download larger files.")
                }
            } else if let metadata {
                Text("\(machine.name) · \(size(metadata.size))")
                Text(reference.path)
                if file != nil { Text("No preview available. Save the original file to open it in another app.") }
            }
        } actions: {
            if file == nil {
                if metadata != nil {
                    Button(offset == 0 ? "Download" : "Resume Download") { load(download: true) }
                        .buttonStyle(.borderedProminent)
                }
                if metadata == nil || failure != nil { Button("Reload") { clear(); load() } }
            }
        }
    }

    @ViewBuilder private func preview(_ file: URL) -> some View {
        if FilePreviewFormat.isVideo(reference.name) {
            VideoFilePreview(url: file)
        } else if let source, FilePreviewFormat(fileName: reference.name) == .markdown, reference.line == nil {
            ScrollView {
                RuntimeMarkdown(text: source.text, machineID: machine.id, workspace: reference.workspace,
                                directory: reference.directory)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
        } else if let source, FilePreviewFormat(fileName: reference.name) != .native {
            RuntimeSourcePreview(text: source.text, name: reference.name, line: reference.line)
        } else if let type = UTType(filenameExtension: file.pathExtension), !type.isDynamic, type != .data {
            QuickLookFilePreview(fileURL: file)
        } else {
            details
        }
    }

    private func load(download: Bool = false) {
        guard work == nil, allowed else { return }
        failure = nil
        let transfer = self.transfer ?? RuntimeFileTransfer(reference, request: transport)
        self.transfer = transfer
        let ranges = status?.allows(.fileRanges) == true
        work = Task {
            defer { if !Task.isCancelled { work = nil } }
            do {
                let info = try await transfer.prepare(ranges: ranges)
                try Task.checkCancellation()
                metadata = info
                guard download || info.size <= RuntimeFileMetadata.editorLimit else { return }
                let url = try await transfer.download { count in
                    if !Task.isCancelled { offset = count }
                }
                let contents = try await transfer.source()
                try Task.checkCancellation()
                guard allowed else { clear(); return }
                source = contents
                file = url
            } catch {
                if !Task.isCancelled {
                    failure = error.localizedDescription
                    if !(error is URLError) {
                        await transfer.clear()
                        guard !Task.isCancelled, self.transfer === transfer else { return }
                        self.transfer = nil
                        metadata = nil
                        offset = 0
                    }
                }
            }
        }
    }

    private func cancel() {
        work?.cancel()
        work = nil
    }

    private func clear() {
        cancel()
        if let transfer { Task { await transfer.clear() } }
        transfer = nil
        file = nil
        source = nil
        metadata = nil
        offset = 0
        editing = false
        exporting = false
    }
}

private nonisolated struct Export: Transferable {
    let file: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { value in SentTransferredFile(value.file) }
            .suggestedFileName { $0.file.lastPathComponent }
    }
}

private struct RuntimeSourcePreview: View {
    let text: String
    let name: String
    let line: Int?
    @State private var lines: [String] = []
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { index in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(verbatim: String(index + 1)).foregroundStyle(.secondary).frame(minWidth: 34, alignment: .trailing)
                            if lines[index].utf8.count > 4_096 {
                                Text(verbatim: lines[index])
                            } else {
                                Text(SyntaxHighlighter.highlight(lines[index],
                                     language: SyntaxHighlighter.language(forFilename: name) ?? "", fontSize: 13))
                            }
                        }
                        .padding(.vertical, 2)
                        .background(index + 1 == line ? Color.accentColor.opacity(0.16) : .clear)
                        .id(index + 1)
                    }
                }.font(.system(size: 13, design: .monospaced)).textSelection(.enabled).padding()
            }
            .task {
                lines = await Self.split(text)
                if let line {
                    await Task.yield()
                    proxy.scrollTo(line, anchor: .leading)
                }
            }
        }
    }

    @concurrent nonisolated static func split(_ text: String) async -> [String] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }
}

#if os(macOS)
/// Share the native preview with the Mac sidebar. Only the local sidebar
/// registers a view for visual comments.
public struct QuickLookFilePreview: NSViewRepresentable {
    let fileURL: URL
    let capture: (NSView) -> Void

    public init(fileURL: URL, capture: @escaping (NSView) -> Void = { _ in }) {
        self.fileURL = fileURL
        self.capture = capture
    }

    public func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        capture(view)
        view.autostarts = false
        view.shouldCloseWithWindow = false
        view.previewItem = fileURL as NSURL
        return view
    }

    public func updateNSView(_ view: QLPreviewView, context: Context) {
        if view.previewItem?.previewItemURL != fileURL { view.previewItem = fileURL as NSURL }
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: QLPreviewView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    public static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}
#else
private struct QuickLookFilePreview: UIViewControllerRepresentable {
    let fileURL: URL
    final class Source: NSObject, QLPreviewControllerDataSource {
        let file: URL
        init(file: URL) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { file as NSURL }
    }
    func makeCoordinator() -> Source { Source(file: fileURL) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let preview = QLPreviewController()
        preview.dataSource = context.coordinator
        return preview
    }
    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}
}
#endif
