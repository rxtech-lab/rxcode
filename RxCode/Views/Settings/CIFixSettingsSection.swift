import RxCodeCore
import SwiftUI

struct CIFixSettingsSection: View {
    @Binding var settings: CIFixSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("GitHub Actions")
                .font(.system(size: ClaudeTheme.size(13), weight: .semibold))

            Toggle("Auto-fix CI failures", isOn: $settings.enabled)
                .toggleStyle(.switch)

            if settings.enabled {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                    GridRow {
                        Text("Automation")
                        Picker("Automation", selection: $settings.automation) {
                            Text("Auto-fix").tag(CIFixSettings.Automation.automatic)
                            Text("Ask before fixing").tag(CIFixSettings.Automation.confirm)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    GridRow(alignment: .firstTextBaseline) {
                        Text("Apply to")
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 16) { scopeOptions }.fixedSize()
                            VStack(alignment: .leading, spacing: 8) { scopeOptions }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }

            Group {
                if !settings.enabled {
                    Text("Start a fix thread when CI fails on a project’s current branch. Manage CI alerts in Notifications.")
                } else if settings.scopes.isEmpty {
                    Text("Select at least one scope to handle CI failures.")
                } else if settings.automation == .confirm {
                    Text("If the current branch matches any selection, Flowcy asks before starting a fix thread.")
                } else {
                    Text("If the current branch matches any selection, Flowcy starts a fix thread automatically.")
                }
            }
            .font(.system(size: ClaudeTheme.size(11)))
            .foregroundStyle(ClaudeTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: ClaudeTheme.size(13)))
    }

    @ViewBuilder private var scopeOptions: some View {
        Toggle("Main", isOn: selection(.main))
        Toggle("Any branch", isOn: selection(.anyBranch))
        Toggle("Open pull requests", isOn: selection(.openPR))
    }

    private func selection(_ scope: CIFixSettings.Scope) -> Binding<Bool> {
        Binding(
            get: { settings.scopes.contains(scope) },
            set: { settings.set(scope, selected: $0) }
        )
    }
}
