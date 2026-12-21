import Foundation
import os
import RxCodeCore

extension AppState {
    // MARK: - Marketplace

    func loadMarketplace(forceRefresh: Bool = false) async {
        let revision = marketplaceStateRevision
        let marketplace = marketplace
        marketplaceLoading = true
        marketplaceSourceError = nil
        defer {
            if revision == marketplaceStateRevision {
                marketplaceLoading = false
            }
        }

        async let catalog = marketplace.fetchCatalog(forceRefresh: forceRefresh)
        async let installed = marketplace.installedPluginNames()

        let fetchedCatalog = await catalog
        let installedNames = await installed
        await marketplace.importInstalledPlugins(catalog: fetchedCatalog, installedNames: installedNames)

        let customSources = await marketplace.customSources()
        guard revision == marketplaceStateRevision else { return }
        marketplaceCatalog = fetchedCatalog
        marketplaceInstalledNames = installedNames
        marketplaceCustomSources = customSources
    }

    func installMarketplacePlugin(_ plugin: MarketplacePlugin) async {
        marketplacePluginStates[plugin.id] = .installing
        do {
            try await marketplace.installPlugin(plugin)
            marketplacePluginStates[plugin.id] = .installed
            marketplaceInstalledNames.insert(plugin.name)
        } catch {
            marketplacePluginStates[plugin.id] = .failed(error.localizedDescription)
            logger.error("Failed to install plugin \(plugin.name): \(error.localizedDescription)")
        }
    }

    func uninstallMarketplacePlugin(_ plugin: MarketplacePlugin) async {
        do {
            try await marketplace.uninstallPlugin(plugin)
            marketplaceInstalledNames.remove(plugin.name)
            marketplacePluginStates[plugin.id] = .notInstalled
        } catch {
            logger.error("Failed to uninstall plugin \(plugin.name): \(error.localizedDescription)")
        }
    }

    @discardableResult
    func addMarketplaceGitSource(url: String, ref: String?) async -> Bool {
        marketplaceSourceError = nil
        do {
            _ = try await marketplace.addCustomGitSource(url: url, ref: ref)
            marketplaceCustomSources = await marketplace.customSources()
            await loadMarketplace(forceRefresh: true)
            return true
        } catch {
            marketplaceSourceError = error.localizedDescription
            logger.error("Failed to add marketplace Git source: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func removeMarketplaceGitSource(_ source: MarketplaceCustomSource) async -> Bool {
        marketplaceSourceError = nil
        do {
            try await marketplace.removeCustomGitSource(source)
            marketplaceCustomSources = await marketplace.customSources()
            await loadMarketplace(forceRefresh: true)
            return true
        } catch {
            marketplaceSourceError = error.localizedDescription
            logger.error("Failed to remove marketplace Git source: \(error.localizedDescription)")
            return false
        }
    }
}
