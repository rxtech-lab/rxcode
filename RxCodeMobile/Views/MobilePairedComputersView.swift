import RxMobilePairing
import RxMobilePairingUI
import SwiftUI

struct MobilePairedComputersView: View {
    @EnvironmentObject private var state: MobileAppState
    var onSelect: ((PairedDesktop) async -> Void)? = nil
    var onPair: (() -> Void)? = nil

    private var records: [PairedComputerRecord] {
        state.pairedDesktops.map {
            PairedComputerRecord(
                pubkeyHex: $0.pubkeyHex,
                displayName: $0.displayName,
                pairedAt: $0.pairedAt,
                lastSeen: $0.lastSeen,
                relayURL: $0.relayURL
            )
        }
    }

    private func desktop(for record: PairedComputerRecord) -> PairedDesktop? {
        state.pairedDesktops.first { $0.id == record.id }
    }

    var body: some View {
        PairedComputersListView(
            computers: records,
            activeComputerID: state.activePairedDesktop?.id,
            activeRoute: state.activeConnectionRoute,
            onSelect: onSelect.map { handler in
                { record in
                    if let target = desktop(for: record) {
                        await handler(target)
                    }
                }
            },
            onSwitchActive: { record in
                if let target = desktop(for: record) {
                    await state.switchPairedDesktop(target)
                }
            },
            onRename: { record, newName in
                if let target = desktop(for: record) {
                    state.renamePairedDesktop(target, to: newName)
                }
            },
            onRemove: { record in
                if let target = desktop(for: record) {
                    await state.removePairedDesktop(target)
                }
            },
            onPairNew: onPair
        )
    }
}
