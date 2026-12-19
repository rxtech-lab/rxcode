import SwiftUI
import RxCodeCore

struct LintResultsInspector: View {
    let workspace: LintWorkspace
    @State private var showingCoverage = false
    @State private var selected: Detail?

    private struct Detail: Identifiable {
        let id = UUID()
        let finding: LintFinding
    }

    private var findings: [LintFinding] { workspace.report?.findings ?? workspace.incoming }
    private var coverage: [LintCoverage] { workspace.report?.coverage ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(workspace.resultsArePreview && (workspace.report != nil || workspace.scanning) ? "Preview" : "Results")
                    .font(.title2.bold())
                Spacer()
                if workspace.scanning {
                    Text("Scanning…").foregroundStyle(.secondary)
                } else if let report = workspace.report {
                    switch report.exitCode {
                    case 0: Label("Passed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case 1:
                        let errors = report.findings.filter { $0.severity == "error" }.count
                        Label(errors == 1 ? "1 error" : "\(errors) errors", systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                    default: Label("Incomplete", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            .padding(.horizontal, 18).padding(.top, 22)
            if let failure = workspace.report?.failure {
                Text(failure).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.top, 10)
            }
            if workspace.scanning || workspace.report != nil {
                Picker("Show", selection: $showingCoverage) {
                    Text("Findings (\(findings.count))").tag(false)
                    Text("Coverage (\(coverage.count))").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented)
                .padding(.horizontal, 18).padding(.vertical, 14)
                if showingCoverage {
                    coverageList
                } else if !findings.isEmpty {
                    results
                } else if !workspace.scanning, workspace.report?.exitCode == 2 {
                    placeholder("Incomplete Scan", symbol: "exclamationmark.triangle", detail: "Check coverage for missing evidence.")
                } else if workspace.scanning {
                    placeholder("Checking Files", symbol: "magnifyingglass", detail: "Findings will appear as they arrive.")
                } else {
                    placeholder("No Findings", symbol: "checkmark.circle", detail: "No issues found with these settings.")
                }
            } else {
                placeholder("No Scan Yet", symbol: "doc.text.magnifyingglass",
                            detail: "Preview this draft on your working copy without saving.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $selected) { item in
            if item.finding.offersSplit {
                LintSplitReview(workspace: workspace, finding: item.finding)
            } else {
                LintSourceLocation(root: workspace.root, finding: item.finding)
            }
        }
        .onChange(of: workspace.scanning) { _, scanning in
            if scanning { showingCoverage = false }
            else if workspace.report?.exitCode == 2 && findings.isEmpty { showingCoverage = true }
        }
    }

    private func placeholder(_ title: String, symbol: String, detail: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(detail)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var coverageList: some View {
        if coverage.isEmpty {
            placeholder("No Coverage Details", symbol: "list.bullet", detail: "No route or provider details were reported.")
        } else {
            List(Array(coverage.enumerated()), id: \.offset) { _, entry in
                VStack(alignment: .leading, spacing: 5) {
                    if entry.status != "verified" {
                        Label(entry.status.capitalized, systemImage: "questionmark.circle").foregroundStyle(.orange)
                    } else if findings.contains(where: {
                        $0.rule == entry.rule && $0.path == entry.path && $0.route == entry.route && $0.message == entry.message
                    }) {
                        Label("Verified with finding", systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    } else {
                        Label("Verified", systemImage: "checkmark.circle").foregroundStyle(.green)
                    }
                    HStack {
                        Text(entry.path.isEmpty ? entry.rule : entry.path).fontWeight(.medium)
                        if let line = entry.range?.start.line, entry.path != ".", !entry.path.isEmpty {
                            Text("Line \(line + 1)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let route = entry.route { Text(route.joined(separator: " → ")).font(.caption) }
                    Text(entry.message).foregroundStyle(.secondary)
                }.padding(.vertical, 5).textSelection(.enabled)
            }.listStyle(.inset)
        }
    }

    private var results: some View {
        let folders = Dictionary(grouping: findings) { finding in
            let dir = (finding.path as NSString).deletingLastPathComponent
            return dir.isEmpty ? "." : dir
        }
        return List {
            ForEach(folders.keys.sorted(), id: \.self) { folder in
                Section {
                    let paths = Dictionary(grouping: folders[folder] ?? [], by: \.path)
                    ForEach(paths.keys.sorted(), id: \.self) { path in
                        let matches = paths[path] ?? []
                        VStack(alignment: .leading, spacing: 8) {
                            Label(path == "." ? "Project root" : (path as NSString).lastPathComponent,
                                  systemImage: matches.first?.rule == "max-folder-files" ? "folder" : "doc.text")
                                .font(.headline).lineLimit(1).truncationMode(.middle)
                            ForEach(Array(matches.enumerated()), id: \.offset) { _, finding in
                                row(finding)
                            }
                        }.padding(.vertical, 7)
                    }
                } header: {
                    Text(folder == "." ? "Project root" : folder).lineLimit(1).truncationMode(.middle)
                }
            }
        }.listStyle(.inset)
    }

    private func row(_ finding: LintFinding) -> some View {
        let folder = finding.rule == "max-folder-files"
        let selectable = !folder || finding.offersSplit
        let error = finding.severity == "error"
        return Button {
            selected = Detail(finding: finding)
        } label: {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: error ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(error ? Color.red : Color.orange)
                    .accessibilityLabel(finding.severity)
                VStack(alignment: .leading, spacing: 5) {
                    Text(finding.message).fixedSize(horizontal: false, vertical: true)
                    if let route = finding.route { Text(route.joined(separator: " → ")).font(.caption) }
                    if finding.offersSplit {
                        Text("Review split…").foregroundStyle(Color.accentColor)
                    } else if folder {
                        Text("No supported split for this folder.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("\(finding.rule) · Line \(finding.range.start.line + 1)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 2)
                if selectable {
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(workspace.busy || !selectable)
    }
}

private struct LintSourceLocation: View {
    let root: String
    let finding: LintFinding
    @Environment(\.dismiss) private var dismiss
    @State private var content: String?
    @State private var selection: NSRange?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if let content {
                    let path = URL(fileURLWithPath: root).appending(path: finding.path)
                    if ["md", "markdown"].contains(path.pathExtension.lowercased()) {
                        MarkdownPreviewView(content: content, baseURL: path.deletingLastPathComponent())
                    } else {
                        ThemedSourcePreview(text: content, language: path.pathExtension, initialSelection: selection)
                    }
                } else if let failure {
                    ContentUnavailableView("Source Unavailable", systemImage: "doc", description: Text(failure))
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(finding.path)
            .navigationSubtitle(finding.message)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .frame(minWidth: 650, idealWidth: 800, maxWidth: .infinity,
               minHeight: 400, idealHeight: 550, maxHeight: .infinity)
        .task {
            do {
                let (text, range) = try await Task.detached { [root, finding] in
                    let project = URL(fileURLWithPath: root).resolvingSymlinksInPath()
                    let file = project.appending(path: finding.path).standardizedFileURL.resolvingSymlinksInPath()
                    guard file.path.hasPrefix(project.path + "/"),
                          try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw LintRunnerError(message: "Select a file inside the project to inspect its source.")
                    }
                    let text = try String(contentsOf: file, encoding: .utf8)
                    return (text, finding.range.selection(in: text as NSString))
                }.value
                selection = range
                content = text
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
