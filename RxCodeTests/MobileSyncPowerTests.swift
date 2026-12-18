import XCTest
@testable import RxCode

@MainActor
final class MobileSyncPowerTests: XCTestCase {
    func testPluggedInModeFollowsPowerChanges() {
        var pluggedIn = false
        let power = MobileSyncPower { pluggedIn }
        power.update(mode: .pluggedIn, hasPairedRelay: true)
        XCTAssertFalse(power.isActive)
        pluggedIn = true
        power.refresh()
        XCTAssertTrue(power.isActive)
        pluggedIn = false
        power.refresh()
        XCTAssertFalse(power.isActive)
    }

    func testAlwaysRequiresPairedRelayAndReleasesOnDisable() {
        let power = MobileSyncPower { false }
        power.update(mode: .always, hasPairedRelay: false)
        XCTAssertFalse(power.isActive)
        power.update(mode: .always, hasPairedRelay: true)
        power.update(mode: .always, hasPairedRelay: true)
        XCTAssertTrue(power.isActive)
        power.update(mode: .never, hasPairedRelay: true)
        XCTAssertFalse(power.isActive)
        power.update(mode: .always, hasPairedRelay: true)
        power.update(mode: .always, hasPairedRelay: false)
        power.refresh()
        XCTAssertFalse(power.isActive)
    }
}
