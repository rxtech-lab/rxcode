import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// The local marketplace uses the Mac's installed plugins and Git sources.
struct SkillMarketView: View {
    @Environment(AppState.self) private var appState
    @State private var showGitSourceSheet = false
    var isEmbedded = false
    var search: String?

    var body: some View {
        SkillMarketplace(
            isEmbedded: isEmbedded,
            plugins: appState.marketplaceCatalog,
            loading: appState.marketplaceLoading,
            isInstalled: { appState.marketplaceInstalledNames.contains($0.name) },
            status: { appState.marketplacePluginStates[$0.id] ?? .notInstalled },
            refresh: { await appState.loadMarketplace(forceRefresh: true) },
            install: { plugin in
                await appState.installMarketplacePlugin(plugin)
                if case .failed(let reason) = appState.marketplacePluginStates[plugin.id] {
                    throw MarketplaceService.MarketplaceError.installFailed(reason)
                }
            },
            remove: { plugin in
                await appState.uninstallMarketplacePlugin(plugin)
                if appState.marketplaceInstalledNames.contains(plugin.name) {
                    throw MarketplaceService.MarketplaceError.uninstallFailed(plugin.name)
                }
            },
            sourceCount: appState.marketplaceCustomSources.count,
            sourceError: appState.marketplaceSourceError,
            manageSources: { showGitSourceSheet = true },
            initialPluginID: search
        )
        .task {
            if appState.marketplaceCatalog.isEmpty {
                await appState.loadMarketplace()
            }
        }
        .sheet(isPresented: $showGitSourceSheet) {
            AddSkillGitSourceSheet()
                .focusable(false)
        }
    }
}

#Preview {
    SkillMarketView()
        .environment(AppState())
        .frame(width: 860, height: 720)
}
