import Foundation
import IOKit.ps
import notify
import os

enum MobileAwakeMode: String {
    case never, pluggedIn, always

    static let defaultsKey = "mobileSync.awakeMode"
}

/// Keep the desktop available for an incoming connection even when every phone
/// is offline. Display sleep, screen locking and explicit system sleep still work.
@MainActor
final class MobileSyncPower {
    private var powerToken: Int32?
    private var activity: NSObjectProtocol?
    private var mode: MobileAwakeMode = .never
    private let onACPower: () -> Bool

    var isActive: Bool { activity != nil }

    init(onACPower: @escaping () -> Bool = {
        IOPSGetTimeRemainingEstimate() == kIOPSTimeRemainingUnlimited
    }) {
        self.onACPower = onACPower
    }

    func update(mode: MobileAwakeMode, hasPairedRelay: Bool) {
        self.mode = hasPairedRelay ? mode : .never
        if self.mode == .pluggedIn {
            if powerToken == nil {
                var token: Int32 = 0
                let status = notify_register_dispatch(kIOPSNotifyPowerSource, &token, .main) { [weak self] _ in
                    Task { @MainActor in self?.refresh() }
                }
                guard status == NOTIFY_STATUS_OK else {
                    Logger(subsystem: "com.idealapp.RxCode", category: "MobileSync")
                        .error("Unable to monitor power source: \(status)")
                    endActivity()
                    return
                }
                powerToken = token
            }
        } else if let powerToken {
            notify_cancel(powerToken)
            self.powerToken = nil
        }
        refresh()
    }

    func refresh() {
        if mode == .always || (mode == .pluggedIn && powerToken != nil && onACPower()) {
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: .idleSystemSleepDisabled,
                    reason: "Keep RxCode available to paired mobile devices"
                )
            }
        } else {
            endActivity()
        }
    }

    private func endActivity() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    isolated deinit {
        if let powerToken { notify_cancel(powerToken) }
        endActivity()
    }
}
