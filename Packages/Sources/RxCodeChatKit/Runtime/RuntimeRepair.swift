import RuntimeProtocol
import SwiftUI

extension EnvironmentValues {
    /// Whether this app can sign in to a runtime's server and start a repair.
    @Entry var canRepairRuntime = false
}

/// What to repair, and the error that led there.
struct RuntimeRepairTarget: Identifiable {
    let machine: ExecutionMachine
    var failure: String?
    var deployLocalBuild = false
    var id: String { machine.id }
}

extension View {
    @ViewBuilder func runtimeRepair(_ target: Binding<RuntimeRepairTarget?>) -> some View {
        #if os(macOS)
            sheet(item: target) { RuntimeRepairSheet(target: $0) }
        #else
            self
        #endif
    }
}

/// A large row that starts one way of setting up or repairing a server.
struct RuntimeChoice: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let symbol: String

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol).font(.title).foregroundStyle(.tint)
                .frame(width: 48, height: 48).background(.tint.opacity(0.1), in: .rect(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.weight(.semibold))
                Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .padding(16)
        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 18))
        .contentShape(Rectangle())
    }
}

#if os(macOS)
    /// Everything a local agent needs to work on a server through a connection
    /// that the user already signed in to. It never carries a password or key.
    public struct RuntimeRepairRequest: Identifiable {
        public let id = UUID()
        public let machine: String
        public let address: String
        /// Runs its last argument on the server. Stops working when the SSH connection closes.
        public let command: [String]
        public let failure: String?
        /// Tests the relay, once the server has been paired.
        public let check: (@MainActor () async throws -> Void)?
        /// Set when the agent should install tools instead of finding a fault.
        public let tools: ServerToolSetup?

        public init(
            machine: String, address: String, command: [String], failure: String?,
            check: (@MainActor () async throws -> Void)? = nil, tools: ServerToolSetup? = nil
        ) {
            self.machine = machine
            self.address = address
            self.command = command
            self.failure = failure
            self.check = check
            self.tools = tools
        }
    }

    /// Cancel setup, or move the signed-in connection to a standalone agent window.
    public struct RuntimeRepairActions {
        public let close: @MainActor () -> Void
        /// Returns the disconnect action once, while setup still owns this connection.
        public let takeConnection: @MainActor () -> (@MainActor () -> Void)?
    }

    /// Supplied by the app, which owns the terminal and the agent chat.
    public struct RuntimeTools {
        let authenticate: RuntimeSSHSetup.Authentication
        let repair: (RuntimeRepairRequest, RuntimeRepairActions) -> AnyView

        public init(
            authenticate: @escaping RuntimeSSHSetup.Authentication,
            repair: @escaping (RuntimeRepairRequest, RuntimeRepairActions) -> AnyView
        ) {
            self.authenticate = authenticate
            self.repair = repair
        }
    }

    extension EnvironmentValues {
        @Entry var runtimeTools: RuntimeTools?
    }

    extension View {
        public func runtimeTools(_ tools: RuntimeTools) -> some View {
            environment(\.runtimeTools, tools).environment(\.canRepairRuntime, true)
        }
    }

    private struct RuntimeRepairSheet: View {
        @Environment(\.dismiss) private var dismiss
        @Environment(\.runtimeTools) private var tools
        let target: RuntimeRepairTarget

        var body: some View {
            NavigationStack {
                if let tools {
                    RuntimeSSHSetup(repairing: target, done: { dismiss() }, authenticate: tools.authenticate)
                }
            }
            .frame(minWidth: 640, idealWidth: 720, minHeight: 560, idealHeight: 660, maxHeight: .infinity)
        }
    }

    #if DEBUG
        extension RuntimeTools {
            fileprivate static let preview = RuntimeTools(
                authenticate: { _, _ in AnyView(EmptyView()) }, repair: { _, _ in AnyView(EmptyView()) })
        }

        #Preview("Repair, signed in") {
            NavigationStack {
                RuntimeSSHSetup(
                    previewing: .init(
                        machine: .init(
                            id: "preview", direct: nil, relay: nil, name: "home-server", sshHost: "server.example",
                            sshUser: "ubuntu")),
                    version: "0.1.0", missing: [.node, .go, .bun, .docker])
            }
            .runtimeTools(.preview)
            .frame(width: 720, height: 660)
        }

        #Preview("Repair, sign in") {
            NavigationStack {
                RuntimeSSHSetup(
                    previewing: .init(
                        machine: .init(
                            id: "preview", direct: nil, relay: nil, name: "home-server", sshHost: "server.example",
                            sshUser: "ubuntu")),
                    version: nil)
            }
            .runtimeTools(.preview)
            .frame(width: 720, height: 660)
        }
    #endif
#endif
