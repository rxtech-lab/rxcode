import UniformTypeIdentifiers
import Intents
import SwiftUI
import UIKit

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        guard let context = extensionContext else { return }
        let host = UIHostingController(rootView: ShareSheet(context: context))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private struct ShareSheet: View {
    let context: NSExtensionContext
    @State private var id = UUID()
    @State private var store: AgentShareStore?
    @State private var people: [ShareRecipient] = []
    @State private var selected: ShareRecipient?
    @State private var items: [AgentShare.Item] = []
    @State private var note = ""
    @State private var busy = true
    @State private var failure: String?

    private var hasFiles: Bool { items.contains { if case .file = $0 { true } else { false } } }

    var body: some View {
        NavigationStack {
            Group {
                if !busy && people.isEmpty {
                    ContentUnavailableView("No agents available", systemImage: "person.crop.circle.badge.questionmark",
                        description: Text("Open Flowcy, sign in and connect to an agent with chat access."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section("Sharing") {
                            ForEach(items.indices, id: \.self) { index in
                                Label(items[index].label, systemImage: icon(items[index]))
                                    .lineLimit(3).font(.subheadline)
                            }
                            TextField("Add a message", text: $note, axis: .vertical).lineLimit(1...4)
                        }
                        Section {
                            ForEach(people) { person in
                                Button {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    selected = person
                                } label: {
                                    HStack(spacing: 12) {
                                        if let data = person.portrait, let image = UIImage(data: data) {
                                            Image(uiImage: image).resizable().scaledToFill()
                                                .frame(width: 44, height: 44).clipShape(Circle())
                                        } else {
                                            Text(String(person.name.prefix(1))).font(.headline)
                                                .frame(width: 44, height: 44).background(.tint.opacity(0.14), in: Circle())
                                        }
                                        VStack(alignment: .leading) {
                                            Text(person.name).font(.headline)
                                            Text(person.source).font(.subheadline).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if selected?.id == person.id {
                                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                                        }
                                    }.contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(hasFiles && !person.acceptsFiles)
                                .accessibilityAddTraits(selected?.id == person.id ? .isSelected : [])
                            }
                        } header: { Text("Send to") } footer: {
                            Text("Open Flowcy to deliver queued items. Flowcy checks chat access before sending.")
                        }
                    }
                }
            }
            .navigationTitle("Share to Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }.disabled(busy && !items.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Queue") { Task { await queue() } }
                        .disabled(selected == nil || busy || items.isEmpty)
                }
            }
            .overlay { if busy { ProgressView().controlSize(.large) } }
            .alert("Can’t Share", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK") { if items.isEmpty { cancel() } }
            } message: { Text(failure ?? "") }
            .task { await prepare() }
        }
    }

    private func icon(_ item: AgentShare.Item) -> String {
        switch item {
        case .file(_, let name): UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .image) == true ? "photo" : "doc"
        case .text: "text.quote"
        case .link: "link"
        }
    }

    private func prepare() async {
        defer { busy = false }
        do {
            let id = id
            let (store, recipients) = try await Task.detached {
                let store = try AgentShareStore.shared()
                try AgentShareStore.makeFolder(store.staging(id))
                return (store, try store.recipients())
            }.value
            self.store = store
            people = recipients
            guard !people.isEmpty else { return }
            items = try await ShareImport.load(context.inputItems.compactMap { $0 as? NSExtensionItem }, into: store.staging(id))
            let suggestion = (context.intent as? INSendMessageIntent)?.conversationIdentifier
            selected = people.first { $0.id == suggestion && (!hasFiles || $0.acceptsFiles) }
        } catch { failure = error.localizedDescription }
    }

    private func queue() async {
        guard let store, let selected, !busy else { return }
        busy = true
        do {
            let share = AgentShare(id: id, created: .now, recipient: selected, items: items, note: note)
            try await Task.detached { try store.commit(share) }.value
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            await selected.donate()
            context.completeRequest(returningItems: nil)
        } catch {
            busy = false
            failure = error.localizedDescription
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func cancel() {
        if let stage = store?.staging(id) { try? FileManager.default.removeItem(at: stage) }
        context.cancelRequest(withError: CocoaError(.userCancelled))
    }
}
