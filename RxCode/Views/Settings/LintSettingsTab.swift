import RxCodeCore
import SwiftUI

/// Keep installation state alive when Settings closes or switches panes.
@MainActor @Observable
final class LintInstallationModel {
    static let shared = LintInstallationModel()
    private(set) var version: LintVersion?
    private(set) var latest: LintVersion?
    private(set) var loaded = false
    private(set) var status: String?
    private(set) var completed = false
    var failure: String?

    private let installation = FlowcyLintInstallation.shared

    func refresh() async {
        version = await installation.installedVersion
        loaded = true
    }

    func checkForUpdates() {
        perform("Checking for updates…") {
            let latest = try await self.installation.latestVersion()
            self.latest = latest
            if let version = self.version, latest <= version { return "Flowcy Lint is up to date." }
            return nil
        }
    }

    func download() {
        perform("Preparing download…") {
            let version = try await self.installation.install(version: self.latest) { message in
                Task { @MainActor in
                    guard self.status != nil, !self.completed else { return }
                    self.status = message
                }
            }
            self.latest = version
            return "Flowcy Lint \(version) installed."
        }
    }

    func remove() {
        perform("Removing Flowcy Lint…") {
            try await FlowcyLintRunner.shared.removeInstallation()
            self.latest = nil
            return "Flowcy Lint removed."
        }
    }

    private func perform(_ message: String, action: @escaping @MainActor () async throws -> String?) {
        guard status == nil else { return }
        status = message
        Task {
            defer {
                status = nil
                completed = false
            }
            do {
                let result = try await action()
                await refresh()
                if let result {
                    completed = true
                    status = result
                    try await Task.sleep(for: .seconds(1.5))
                }
            } catch is CancellationError {
                await refresh()
            } catch {
                await refresh()
                failure = error.localizedDescription
            }
        }
    }
}

struct LintSettingsTab: View {
    private let model = LintInstallationModel.shared
    @State private var confirmingRemoval = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 14) {
                    Image(systemName: "checkmark.rectangle.stack")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(ClaudeTheme.accent)
                        .frame(width: 48, height: 48)
                        .background(ClaudeTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Flowcy Lint").font(.title2.bold())
                        Text("Checks project files against your global and project rules.")
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Installed version").font(.headline)
                            if let version = model.version {
                                Label("v\(version.description)", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(ClaudeTheme.statusSuccess)
                            } else {
                                Text(model.loaded ? "Not installed" : "Checking…").foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let version = model.version {
                            if let latest = model.latest, latest > version {
                                Button("Update to v\(latest.description)") { model.download() }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                Button("Check for Updates") { model.checkForUpdates() }
                            }
                        } else {
                            Button("Download Flowcy Lint", systemImage: "arrow.down.circle") { model.download() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    if model.version != nil {
                        Divider()
                        HStack {
                            Text("Remove the runner and Swift helper from this Mac. Your rules will be kept.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 16)
                            Button("Remove…", role: .destructive) { confirmingRemoval = true }
                                .confirmationDialog("Remove Flowcy Lint from this Mac?",
                                                    isPresented: $confirmingRemoval, titleVisibility: .visible) {
                                    Button("Remove Flowcy Lint", role: .destructive) { model.remove() }
                                    Button("Cancel", role: .cancel) {}
                                } message: {
                                    Text("Lint checks will stop for all projects until you download Flowcy Lint again. Global and project rules will be kept.")
                                }
                        }
                    }
                }
                .padding(16)
                .background(.quinary, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }
                Label("RxCode verifies the signed GitHub release for this Mac. Track progress or cancel in Downloads.",
                      systemImage: "checkmark.shield")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(!model.loaded || model.status != nil)
        .overlay {
            if let status = model.status { LintProgress(text: status, completed: model.completed) }
        }
        .task { await model.refresh() }
        .alert("Flowcy Lint", isPresented: Binding(
            get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.failure ?? "") }
    }
}
