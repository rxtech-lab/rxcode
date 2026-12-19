import SwiftUI

struct MobileAvailabilitySection: View {
    @Binding var mode: MobileAwakeMode

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Keep Mac awake for mobile access", selection: $mode) {
                Text("Never").tag(MobileAwakeMode.never)
                Text("While plugged in").tag(MobileAwakeMode.pluggedIn)
                Text("Always").tag(MobileAwakeMode.always)
            }
            .pickerStyle(.menu)
            .fixedSize()
            Text("With a paired device and its relay enabled, RxCode can prevent idle sleep while the display is off. Keep the lid open. A sleeping Mac can’t respond to your phone.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if mode == .always {
                Label("Keeping your Mac awake on battery uses more power.", systemImage: "battery.25percent")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
