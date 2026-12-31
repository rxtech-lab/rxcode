import Security
import XCTest
@testable import RxCode

final class RxAuthKeychainTests: XCTestCase {
    func testDuplicateOnAddRetriesUpdateOnce() {
        var updates = 0
        let status = KeychainHelper.upsert {
            updates += 1
            return updates == 1 ? errSecItemNotFound : errSecSuccess
        } add: {
            errSecDuplicateItem
        }
        XCTAssertEqual(status, errSecSuccess)
        XCTAssertEqual(updates, 2)
    }

    func testDeniedUpdateDoesNotTryToAdd() {
        let status = KeychainHelper.upsert {
            errSecAuthFailed
        } add: {
            XCTFail("A denied update must leave the existing item alone")
            return errSecSuccess
        }
        XCTAssertEqual(status, errSecAuthFailed)
    }

    func testDuplicateDoesNotMaskFailedRetry() {
        var updates = 0
        let status = KeychainHelper.upsert {
            updates += 1
            return updates == 1 ? errSecItemNotFound : errSecInteractionNotAllowed
        } add: {
            errSecDuplicateItem
        }
        XCTAssertEqual(status, errSecInteractionNotAllowed)
        XCTAssertEqual(updates, 2)
    }

    func testRepeatedSignInReplacesTokensAndLogoutClearsThem() throws {
        let service = "app.rxlab.flowcy.tests.rxauth.\(UUID().uuidString)"
        let storage = RxAuthKeychainStorage(service: service)
        defer { try? storage.clearAll() }
        try storage.saveAccessToken("old-access")
        try storage.saveRefreshToken("old-refresh")
        try storage.saveExpiresAt(.distantPast)

        let next = RxAuthKeychainStorage(service: service)
        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        try next.saveAccessToken("new-access")
        try next.saveRefreshToken("new-refresh")
        try next.saveExpiresAt(expiry)
        XCTAssertEqual(storage.getAccessToken(), "new-access")
        XCTAssertEqual(storage.getRefreshToken(), "new-refresh")
        XCTAssertEqual(storage.getExpiresAt(), expiry)

        try next.clearAll()
        XCTAssertNil(storage.getAccessToken())
        XCTAssertNil(storage.getRefreshToken())
        XCTAssertNil(storage.getExpiresAt())
    }
}
