import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct MCPMarketplaceSheet: View {
    @Environment(AppState.self) private var appState
    @State private var authenticationServer: MCPServerInfo?
    private let client = MCPMarketplaceClient()
    var search = ""

    var body: some View {
        MCPMarketplace(client: client, search: search, action: { entry in
            guard let installed = installedServer(for: entry) else { return .install() }
            if installed.marketplace != nil, installed.status == .needsAuth {
                return .authenticate { authenticationServer = installed }
            }
            return .installed
        }, install: install)
        .sheet(item: $authenticationServer) { server in
            MCPServerAuthenticationSheet(server: server, showAuthLater: true)
        }
    }

    private func installedServer(for entry: MCPMarketplaceClient.Entry) -> MCPServerInfo? {
        appState.mcpServers.first {
            $0.marketplace?.slug == entry.slug || $0.name.caseInsensitiveCompare(entry.serverName) == .orderedSame
        }
    }

    private func install(_ entry: MCPMarketplaceClient.Entry) async throws {
        let record = try entry.record(client: client)
        try await appState.mcp.installMarketplaceServer(
            record, scope: entry.config.defaultScope ?? .user, projectPath: appState.activeProjectPath)
        await appState.refreshMCPServers()
        guard let server = installedServer(for: entry) else { return }
        await appState.probeMCPServer(info: server)
        if entry.authType == "oauth" || !entry.fields.isEmpty || appState.mcpProbeResults[server.id]?.requiresAuthentication == true {
            authenticationServer = server
        }
    }
}

extension MCPServerInfo {
    var isMCPRouter: Bool {
        marketplace?.slug == "mcprouter" || URL(string: endpoint, encodingInvalidCharacters: false)?.host?.lowercased() == "mcprouter.app"
    }
}
