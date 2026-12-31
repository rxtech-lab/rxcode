import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Compact runtime host switcher for the Containers and Kubernetes sidebars.
struct RemoteRuntimeTargetPicker: View {
    let selection: RemoteRuntimeTarget
    let localSubtitle: String
    let remoteSubtitle: String
    let disabled: Bool
    let select: (RemoteRuntimeTarget) -> Void

    var body: some View {
        let machines = RemoteAgents.machines
        if !machines.isEmpty || selection.isRemote {
            HStack(spacing: 9) {
                Image(systemName: selection.isRemote ? "server.rack" : "desktopcomputer")
                    .font(.system(size: 16))
                    .foregroundStyle(selection.isRemote ? ClaudeTheme.statusRunning : ClaudeTheme.accent)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Runtime")
                        .font(.caption)
                        .foregroundStyle(ClaudeTheme.textSecondary)
                    Menu {
                        Button {
                            select(.local)
                        } label: {
                            Label(
                                "This Mac (\(localSubtitle))",
                                systemImage: selection == .local ? "checkmark" : "desktopcomputer"
                            )
                        }
                        if !machines.isEmpty {
                            Divider()
                            Section("Remote Runtimes") {
                                ForEach(machines) { machine in
                                    let isSelected = selection == .remote(machine.id)
                                    let suffix = machine.isConnected ? remoteSubtitle : "Offline"
                                    Button {
                                        select(.remote(machine.id))
                                    } label: {
                                        Label(
                                            "\(machine.name) · \(suffix)",
                                            systemImage: isSelected ? "checkmark" : "server.rack"
                                        )
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(selection.displayName)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if selection.isRemote {
                                Circle()
                                    .fill(selection.isConnected ? ClaudeTheme.statusSuccess : ClaudeTheme.textTertiary)
                                    .frame(width: 6, height: 6)
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .font(.callout.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(disabled)
                    .accessibilityLabel("Target runtime")
                    .accessibilityValue(selection.displayName)
                    .help("Switch between this Mac and paired remote runtimes")
                }
            }
        }
    }
}
