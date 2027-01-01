import Foundation
import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// Invites a browser whose key is already known to a runtime.
@MainActor
enum RuntimeBrowserLink {
    static func pair(
        _ client: String, with machine: ExecutionMachine, manageAgents: Bool = false,
        request: (RuntimeCommand) async throws -> RuntimeReply,
        deliver: @MainActor (String) async throws -> Void,
        pause: () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        now: () -> Date = { Date() }
    ) async throws {
        guard machine.relay != nil else {
            throw RuntimeFailure(String(localized: "Browsers reach a machine through a relay. Turn on the relay for \(machine.name), then try again.", bundle: .module))
        }
        guard let invitation = try await request(.invite(.open(direct: machine.direct, relay: machine.relay))).invitation,
              invitation.runtime == machine.id else {
            throw RuntimeFailure("The runtime didn't return an invitation.")
        }
        do {
            try await deliver(invitation.link(displayName: machine.name))
            let code = try await answer(to: invitation, request: request, pause: pause, now: now)
            // The code is derived from the joining device's key, so a match proves it is this browser.
            guard code == invitation.confirmation(for: client) else {
                throw RuntimeFailure(String(localized: "A different device answered, so nothing was paired.", bundle: .module))
            }
            let confirm = RuntimeCommand.invite(manageAgents
                ? .confirmWithAgents(invitation.id, code: code) : .confirm(invitation.id, code: code))
            // The runtime accepts a repeated approval, so a lost reply is safe to retry.
            do { _ = try await request(confirm) } catch is URLError { _ = try await request(confirm) }
        } catch {
            _ = try? await request(.invite(.cancel(invitation.id)))
            throw error
        }
    }

    private static func answer(
        to invitation: RuntimeInvitation, request: (RuntimeCommand) async throws -> RuntimeReply,
        pause: () async throws -> Void, now: () -> Date
    ) async throws -> String {
        while now() < invitation.expires {
            try await pause()
            do {
                if let code = try await request(.invite(.poll(invitation.id))).code { return code }
            } catch is URLError {
                // The invitation stays valid while the connection recovers.
            }
        }
        throw RuntimeFailure(String(localized: "Your browser didn’t answer. Keep the Flowcy page open, then try again.", bundle: .module))
    }
}

#if os(macOS)
extension RemoteAgents {
    public static func pairBrowser(
        _ client: String, with id: String, manageAgents: Bool = false, deliver: @MainActor (String) async throws -> Void
    ) async throws {
        let directory = RuntimeDirectory.shared
        guard let machine = directory.machines.first(where: { $0.id == id }) else {
            throw RuntimeFailure(String(localized: "This machine is no longer paired with this Mac.", bundle: .module))
        }
        if directory.statuses[id] == nil { try await directory.refresh(machine) }
        guard directory.statuses[id]?.allows(.invites) == true else {
            throw RuntimeFailure(String(localized: "This Mac isn’t allowed to invite devices to \(machine.name). Run rxcode pair on it, then paste the link in your browser.", bundle: .module))
        }
        if manageAgents && directory.statuses[id]?.allows(.agentInvites) != true {
            throw RuntimeFailure(String(localized: "This runtime cannot grant agent access. Update it and check this Mac’s device permissions.", bundle: .module))
        }
        try await RuntimeBrowserLink.pair(client, with: machine, manageAgents: manageAgents, request: { try await directory.request($0, on: machine) }, deliver: deliver)
    }
}

/// Coding agents, skills or MCP servers on one paired runtime, opened from a setup link.
public struct RuntimeSetupSheet: View {
    public enum Page { case agents, skills, mcp }
    @Environment(\.dismiss) private var dismiss
    private let directory = RuntimeDirectory.shared
    private let machine: String
    private let page: Page
    private let search: String?

    /// - Parameter search: Opens the catalog with this search.
    public init(_ page: Page, machine: String, search: String? = nil) {
        self.page = page
        self.machine = machine
        self.search = search
    }

    public var body: some View {
        NavigationStack {
            Group {
                if let machine = directory.machines.first(where: { $0.id == machine }) {
                    RemoteConfiguration(
                        machine: machine, kind: page == .agents ? nil : page == .skills ? .skill : .mcp, search: search)
                } else {
                    ContentUnavailableView(
                        "Machine unavailable", systemImage: "network.slash",
                        description: Text("This machine isn’t paired with this Mac. Pair it in Settings, then open the link again."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(page == .agents ? "Coding Agents" : page == .skills ? "Skills" : "MCP Servers")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .runtimeSize()
    }
}
#endif
