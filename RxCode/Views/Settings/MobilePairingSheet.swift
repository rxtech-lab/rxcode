import RxCodeCore
import RxCodeSync
import RxMobilePairingUI
import SwiftUI

// MARK: - Pairing sheet

struct PairingSheet: View {
    @ObservedObject var sync: MobileSyncService

    init(sync: MobileSyncService, catalog: RelayPresetCatalog) {
        self.sync = sync
    }

    private var bridgeServers: [BridgeRelayServer] {
        sync.savedRelayServers.map {
            BridgeRelayServer(id: $0.id, name: $0.name, url: $0.url, isEnabled: $0.isEnabled)
        }
    }

    private var connectedServerIDs: Set<UUID> {
        Set(sync.savedRelayServers.compactMap { server in
            sync.relayConnectionStates[server.id] == .connected ? server.id : nil
        })
    }

    var body: some View {
        DesktopPairingSheet(
            servers: bridgeServers,
            connectedServerIDs: connectedServerIDs,
            pendingRequest: sync.pendingPairing,
            appDisplayName: "RxCode",
            beginPairing: { selected in
                guard let server = sync.savedRelayServers.first(where: { $0.id == selected.id }) else {
                    return nil
                }
                return sync.beginPairing(viaServer: server)
            },
            acceptPairing: {
                await sync.acceptPendingPairing()
            },
            cancelPairing: {
                sync.cancelPairing()
            }
        )
    }
}
