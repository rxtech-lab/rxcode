import RxCodeChatKit
import RxCodeCore
import RxCodeDesignKit
import SwiftUI

extension DesignStudioView {
    private var issueComments: [DesignComment] {
        displayedVersion.map { notes(for: $0).filter { $0.status == .open || $0.status == .orphaned } } ?? []
    }

    private var issues: [DesignIssue] {
        displayedVersion?.mock?.validate() ?? []
    }

    private var issueCount: Int { issueComments.count + issues.count }

    @ToolbarContentBuilder var studioToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            DesignPlanButton(context: room.designContext(for: displayedVersion ?? requestedVersion))
        }
        if !room.designVersions.isEmpty {
            ToolbarItem(placement: .navigation) { versionMenu }
        }
        ToolbarItem(placement: .principal) {
            if isWebDesign {
                Picker("Browser interaction", selection: $webInteraction) {
                    Text("Interact").tag(DesignInteraction.interact)
                    Text("Comment").tag(DesignInteraction.select)
                }
                .pickerStyle(.segmented).fixedSize()
                .help("Interact with the website, or click elements to comment on them")
                .accessibilityIdentifier("design-interaction")
            } else {
                Picker("Canvas interaction", selection: $interaction) {
                    Text("Select").tag(DesignInteraction.select)
                    Text("Interact").tag(DesignInteraction.interact)
                }
                .pickerStyle(.segmented).fixedSize()
                .help("Select elements to comment on them, or interact with the mock UI")
                .accessibilityIdentifier("design-interaction")
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Toggle(isOn: Binding(get: { panel == .services }, set: { panel = $0 ? .services : .chat })) {
                Label("Test Services", systemImage: "externaldrive.connected.to.line.below")
            }
            .toggleStyle(.button).labelStyle(.titleAndIcon)
            .help("Test Services").accessibilityIdentifier("design-test-services")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { showingIssues.toggle() } label: {
                Label("Issues (\(issueCount))", systemImage: issueCount > 0 ? "exclamationmark.bubble" : "text.bubble")
            }
            .labelStyle(.titleAndIcon)
            .help("Review open comments and layout problems")
            .accessibilityIdentifier("design-issues")
            .popover(isPresented: $showingIssues) {
                DesignIssuesPopover(comments: issueComments, issues: issues, canSend: room.canRunDesign) { comments, problems in
                    showingIssues = false
                    app.reworkDesign(
                        room: room,
                        baseVersionID: displayedVersion?.id ?? requestedVersion?.id,
                        commentIDs: comments,
                        issues: problems,
                        cwd: cwd
                    )
                }
            }
        }
        if let approveTarget = displayedVersion {
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { approveButton(approveTarget) }
        }
    }

    private var unpublishedThreads: [DesignThread] {
        let published = Set(room.designVersions.map(\.id))
        return (room.plan.pastDesignThreads ?? []).filter { !published.contains($0.id) }
    }

    private var versionMenu: some View {
        Menu {
            if let current = room.plan.designThreadID, !room.designVersions.contains(where: { $0.id == current }) {
                Button("Current iteration", systemImage: "bubble.left.and.bubble.right") {
                    selectedThreadID = nil
                    versionID = room.plan.designChat?.first?.settings?.baseID
                    panel = .chat
                }
                Divider()
            }
            ForEach(room.designVersions.reversed()) { v in
                Button("v\(v.number) · \(v.title)") {
                    versionID = v.id
                    selectedThreadID = v.id
                    if v.isWeb {
                        webPreview.show(version: v, storageBaseURL: app.threadStore.storageRootURL)
                    }
                }
            }
            if !unpublishedThreads.isEmpty {
                Menu("Unpublished threads") {
                    ForEach(unpublishedThreads.reversed()) { thread in
                        let first = thread.messages.first
                        let title = first?.text.isEmpty == false ? first?.text : first?.items.first?.title
                        Button(ChatSession.placeholderTitle(from: title ?? "Design request")) {
                            selectedThreadID = thread.id
                            versionID = first?.settings?.baseID
                            panel = .chat
                        }
                    }
                }
            }
            if !room.designVersions.isEmpty {
                Divider()
                Button("Start from Scratch…", systemImage: "eraser") { confirmingReset = true }
                    .disabled(!room.canRunDesign)
            }
        } label: {
            Label("v\(displayedVersion?.number ?? 0)", systemImage: "square.stack.3d.up").labelStyle(.titleAndIcon)
        }
        .help("Switch between design versions and their threads")
        .accessibilityIdentifier("design-versions")
    }

    private func approveButton(_ version: DesignVersion) -> some View {
        let approved = room.plan.approvedDesignVersionID == version.id
        return Button {
            if activeSimulatorMode, simulator.confirmed?.id != version.id {
                if let seen = simulator.confirmed ?? simulator.lastConfirmed {
                    approvalWarning = String(localized: "Simulator is showing v\(seen.number). Approve v\(version.number) anyway?")
                } else {
                    approvalWarning = String(localized: "Simulator has not confirmed a version. Approve v\(version.number) anyway?")
                }
            } else { approve() }
        } label: {
            Label(approved ? String(localized: "Approved") : String(localized: "Approve v\(version.number)"),
                  systemImage: approved ? "checkmark.seal.fill" : "checkmark.seal")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!room.canRunDesign || approved)
        .help(room.canRunDesign ? "Approve the selected design" : "Wait for the current turn to finish")
        .accessibilityIdentifier("design-approve")
    }
}

private struct DesignPlanButton: View {
    let context: DesignPlanContext
    @State private var showingPlan = false

    private var label: String {
        context.number.map { String(localized: "Plan v\($0)") } ?? String(localized: "Plan goal")
    }

    var body: some View {
        Button { showingPlan = true } label: {
            Label {
                Text(verbatim: label + " · " + ChatSession.placeholderTitle(from: context.goal))
                    .lineLimit(1)
                    .frame(maxWidth: 210, alignment: .leading)
            } icon: {
                Image(systemName: "doc.text")
            }
            .labelStyle(.titleAndIcon)
        }
        .help([label, context.version?.title, context.goal].compactMap { $0 }.joined(separator: " · "))
        .accessibilityIdentifier("design-source-plan")
        .sheet(isPresented: $showingPlan) {
            NavigationStack {
                ScrollView {
                    MarkdownContentView(text: context.version?.portableMarkdown ?? context.promptText)
                        .frame(maxWidth: 740, alignment: .leading)
                        .padding(24)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(label)
                .navigationSubtitle(context.version?.title ?? context.goal)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingPlan = false }
                            .accessibilityIdentifier("design-source-plan-done")
                    }
                }
            }
            .frame(minWidth: 520, idealWidth: 720, minHeight: 400, idealHeight: 600, maxHeight: .infinity)
        }
    }
}
