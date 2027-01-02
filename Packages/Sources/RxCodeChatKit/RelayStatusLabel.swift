import RxCodeCore
import SwiftUI

/// Refresh only while the route is visible and the app is active.
public struct RelayStatusLabel: View {
    @Environment(\.scenePhase) private var phase
    @State private var reading: RelayMeasurement?
    private let endpoint: URL?
    private let machineID: String?

    public init(endpoint: URL) {
        self.endpoint = endpoint
        machineID = nil
    }

    init(machineID: String) {
        self.machineID = machineID
        endpoint = nil
    }

    public var body: some View {
        let title = endpoint == nil ? "Relay server" : "Relay endpoint check"
        LabeledContent(title, value: reading?.summary ?? "Measuring…")
            .monospacedDigit()
            .accessibilityIdentifier("relay-measurement")
            .task(id: phase) {
                reading = nil
                guard phase == .active else { return }
                while !Task.isCancelled {
                    let result: RelayMeasurement
                    if let endpoint {
                        result = await RelayMeasurement.checkEndpoint(endpoint)
                    } else if let machineID {
                        result = await RuntimeDirectory.shared.measureRelay(for: machineID)
                    } else { return }
                    guard !Task.isCancelled else { return }
                    reading = result
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                }
            }
    }
}
