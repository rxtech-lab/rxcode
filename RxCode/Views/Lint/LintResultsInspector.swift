import SwiftUI
import RxCodeCore

struct LintResultsInspector: View {
    let workspace: LintWorkspace
    @State private var showingCoverage = false
    @State private var severity: Severity = .all
    private enum Severity { case all, error, warning }

    @State private var selected: Detail?

    private struct Detail: Identifiable {
        let id = UUID()
        let finding: LintFinding
    }

    private var findings: [LintFinding] { workspace.report?.findings ?? workspace.incoming }
    private var coverage: [LintCoverage] { workspace.report?.coverage ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if workspace.scanning || workspace.report != nil {
                header
                if let failure = workspace.report?.failure {
                    Text(failure).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.bottom, 12)
                }
                Divider()
                if showingCoverage {
                    coverageList
                } else if !findings.isEmpty {
                    if filtered.isEmpty {
                        ContentUnavailableView {
                            Label("No Matching Findings", systemImage: "line.3.horizontal.decrease")
                        } actions: {
                            Button("Show All") { severity = .all }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        results
                    }
                } else if !workspace.scanning, workspace.report?.exitCode == 2 {
                    placeholder("Incomplete Scan", symbol: "exclamationmark.triangle", detail: "Check coverage for missing evidence.")
                } else if workspace.scanning {
                    placeholder("Checking Files", symbol: "magnifyingglass", detail: "Findings will appear as they arrive.")
                } else {
                    placeholder("No Findings", symbol: "checkmark.circle", detail: "No issues found with these settings.")
                }
            } else if workspace.status == nil {
                placeholder("No Results", symbol: "doc.text.magnifyingglass",
                            detail: "Choose Run Again to check the project.")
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
        .onChange(of: workspace.scanning, initial: true) { _, scanning in
            if scanning {
                showingCoverage = false
                severity = .all
            } else if workspace.report?.exitCode == 2 && findings.isEmpty && !coverage.isEmpty {
                showingCoverage = true
            }
        }
    }

    private var filtered: [LintFinding] {
        switch severity {
        case .all: findings
        case .error: findings.filter { $0.severity == "error" }
        case .warning: findings.filter { $0.severity == "warning" }
        }
    }

    private var header: some View {
        let errors = findings.count { $0.severity == "error" }
        let warnings = findings.count { $0.severity == "warning" }
        return VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(workspace.resultsArePreview ? "Draft Preview" : "Scan Results").font(.title.bold())
                Spacer()
                if workspace.scanning {
                    if let progress = workspace.progress {
                        fileCount(progress.filesScanned)
                    } else {
                        ProgressView().controlSize(.small)
                        Text("Scanning…").foregroundStyle(.secondary)
                    }
                } else if let report = workspace.report {
                    if let count = report.filesScanned { fileCount(count) }
                    switch report.exitCode {
                    case 0:
                        status("Passed", symbol: "checkmark.circle.fill", color: ClaudeTheme.statusSuccess)
                    case 1:
                        status(errors == 1 ? "1 error" : "\(errors) errors",
                               symbol: "xmark.circle.fill", color: ClaudeTheme.statusError)
                    default:
                        status("Incomplete", symbol: "exclamationmark.triangle.fill", color: ClaudeTheme.statusWarning)
                    }
                }
            }
            if let progress = workspace.progress {
                if let percentage = progress.percentage {
                    VStack(spacing: 6) {
                        HStack {
                            Text(progress.rule.isEmpty
                                 ? (progress.completed == progress.total ? "Finishing…" : "Scanning files…")
                                 : progress.rule)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(progress.total == 1 ? "\(progress.completed) of 1 rule complete" : "\(progress.completed) of \(progress.total) rules complete")
                                .foregroundStyle(.secondary)
                            Text("\(percentage)%").fontWeight(.semibold)
                        }
                        .font(.callout).monospacedDigit()
                        ProgressView(value: Double(progress.completed), total: Double(progress.total))
                            .progressViewStyle(.linear)
                            .accessibilityLabel("Lint rules completed")
                    }
                } else {
                    Text("No rules enabled").foregroundStyle(.secondary)
                }
            }
            HStack {
                Picker("Show", selection: $showingCoverage) {
                    Text("Findings (\(findings.count))").tag(false)
                    Text("Coverage (\(coverage.count))").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                if !showingCoverage && !findings.isEmpty {
                    Picker("Severity", selection: $severity) {
                        Text("All severities").tag(Severity.all)
                        Text("Errors (\(errors))").tag(Severity.error)
                        Text("Warnings (\(warnings))").tag(Severity.warning)
                    }.labelsHidden().fixedSize()
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 16)
    }

    private func fileCount(_ count: Int) -> some View {
        Text(count == 1 ? "1 file scanned" : "\(count.formatted()) files scanned")
            .foregroundStyle(.secondary).monospacedDigit()
    }

    private func status(_ title: LocalizedStringKey, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.callout.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(color.opacity(0.1), in: Capsule())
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
                        Label(entry.status.capitalized, systemImage: "questionmark.circle").foregroundStyle(ClaudeTheme.statusWarning)
                    } else if findings.contains(where: {
                        $0.rule == entry.rule && $0.path == entry.path && $0.route == entry.route && $0.message == entry.message
                    }) {
                        Label("Verified with finding", systemImage: "exclamationmark.circle").foregroundStyle(ClaudeTheme.statusError)
                    } else {
                        Label("Verified", systemImage: "checkmark.circle").foregroundStyle(ClaudeTheme.statusSuccess)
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
            }.listStyle(.inset).scrollContentBackground(.hidden).padding(.horizontal, 10)
        }
    }

    private var results: some View {
        let folders = Dictionary(grouping: filtered) { finding in
            let dir = (finding.path as NSString).deletingLastPathComponent
            return dir.isEmpty ? "." : dir
        }
        return List {
            ForEach(folders.keys.sorted(), id: \.self) { folder in
                Section {
                    let paths = Dictionary(grouping: folders[folder] ?? [], by: \.path)
                    ForEach(paths.keys.sorted(), id: \.self) { path in
                        let matches = paths[path] ?? []
                        VStack(alignment: .leading, spacing: 10) {
                            Label(path == "." ? "Project root" : (path as NSString).lastPathComponent,
                                  systemImage: matches.first?.rule == "max-folder-files" ? "folder" : "doc.text")
                                .font(.headline).lineLimit(1).truncationMode(.middle)
                            ForEach(Array(matches.enumerated()), id: \.offset) { index, finding in
                                if index > 0 { Divider().padding(.leading, 28) }
                                row(finding).padding(.leading, 4)
                            }
                        }.padding(14)
                        .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
                        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }
                        .listRowSeparator(.hidden)
                    }
                } header: {
                    Text(folder == "." ? "Project root" : folder).lineLimit(1).truncationMode(.middle)
                }
            }
        }.listStyle(.inset).scrollContentBackground(.hidden).padding(.horizontal, 10)
    }

    @ViewBuilder
    private func row(_ finding: LintFinding) -> some View {
        let folder = finding.rule == "max-folder-files"
        let selectable = !folder || finding.offersSplit
        let error = finding.severity == "error"
        let label = HStack(alignment: .top, spacing: 10) {
            Image(systemName: error ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(error ? ClaudeTheme.statusError : ClaudeTheme.statusWarning)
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
        if selectable && !workspace.busy {
            Button { selected = Detail(finding: finding) } label: { label }
                .buttonStyle(.plain)
        } else {
            label
        }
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
