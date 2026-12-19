import SwiftUI

struct LintSplitReview: View {
    let workspace: LintWorkspace
    let finding: LintFinding
    @Environment(\.dismiss) private var dismiss
    @State private var proposal: LintSplit?
    @State private var failure: String?
    @State private var applying = false
    @State private var revision = UUID()
    @State private var confirming = false
    @State private var collapsed: Set<String> = []

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView {
                        Label("Split Unavailable", systemImage: "folder.badge.questionmark")
                    } description: {
                        Text(failure).textSelection(.enabled)
                    } actions: {
                        Button("Refresh") {
                            self.failure = nil
                            revision = UUID()
                        }
                    }
                } else if let proposal {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .top, spacing: 18) {
                                structure("Current", paths: proposal.moves.map(\.from))
                                structure("Proposed", paths: Array(Set(proposal.moves.map(\.to) + (proposal.edits ?? []).map(\.path))))
                            }
                            if let edits = proposal.edits, !edits.isEmpty {
                                Divider()
                                Text("Imports and file changes").font(.headline)
                                // Show new imports before the individual package renames.
                                ForEach(edits.sorted { $0.before.isEmpty && !$1.before.isEmpty }, id: \.path) { edit in
                                    DisclosureGroup(edit.path, isExpanded: Binding(
                                        get: { !collapsed.contains(edit.path) },
                                        set: { if $0 { collapsed.remove(edit.path) } else { collapsed.insert(edit.path) } }
                                    )) {
                                        if edit.before.isEmpty {
                                            source(edit.after)
                                        } else {
                                            HStack(alignment: .top) {
                                                source(edit.before)
                                                source(edit.after)
                                            }
                                        }
                                    }
                                }
                            }
                        }.padding(20)
                    }
                    .disabled(applying)
                    .overlay { if applying { LintProgress(text: "Rechecking and applying changes…") } }
                } else {
                    LintProgress(text: "Validating a copy of this folder…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Review Split")
            .navigationSubtitle(finding.message)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(applying) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { confirming = true }.disabled(proposal == nil || applying)
                }
            }
        }
        .interactiveDismissDisabled(applying)
        .frame(minWidth: 760, idealWidth: 900, maxWidth: .infinity,
               minHeight: 480, idealHeight: 620, maxHeight: .infinity)
        .task(id: revision) {
            do { proposal = try await workspace.previewSplit(path: finding.path) }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .confirmationDialog("Apply this split to the working copy?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Apply Changes") { apply() }
            Button("Cancel", role: .cancel) { }
        }
    }

    private func structure(_ title: String, paths: [String]) -> some View {
        let directories = Dictionary(grouping: paths) { ($0 as NSString).deletingLastPathComponent }
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ForEach(directories.keys.sorted(), id: \.self) { directory in
                Label(directory.isEmpty ? "Project root" : directory, systemImage: "folder")
                ForEach((directories[directory] ?? []).sorted(), id: \.self) {
                    Label(($0 as NSString).lastPathComponent, systemImage: "doc.text")
                        .padding(.leading, 18)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func source(_ text: String) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: text)
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 140, maxHeight: 240, alignment: .topLeading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func apply() {
        guard let proposal else { return }
        applying = true
        Task {
            defer { applying = false }
            do {
                try await workspace.applySplit(path: finding.path, revision: proposal.revision)
                dismiss()
            } catch {
                self.proposal = nil
                failure = error.localizedDescription
            }
        }
    }
}
