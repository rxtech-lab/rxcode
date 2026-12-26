import RxCodeCore
import SwiftUI

struct MobileAvailabilitySection: View {
    @ObservedObject var sync: MobileSyncService

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(
                get: { MobileSyncService.directPathsEnabledSetting },
                set: { sync.setDirectPathsEnabled($0) }
            )) {
                Label("Connect directly when nearby", systemImage: "wifi")
            }
            .toggleStyle(.switch)
            Text("On the same network, your devices can skip the relay server.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            Picker(selection: $sync.awakeMode) {
                Text("Never").tag(MobileAwakeMode.never)
                Text("While plugged in").tag(MobileAwakeMode.pluggedIn)
                Text("Always").tag(MobileAwakeMode.always)
            } label: {
                Label("Keep this Mac awake", systemImage: "moon")
            }
            .pickerStyle(.menu)
            Text(sync.awakeMode == .always
                 ? "Keep the lid open. Staying awake uses more battery."
                 : "Your phone can only reach this Mac when it’s awake. Keep the lid open.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(18)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 14))
    }
}
