import CommonCrypto
import SQLite3
import WebKit
import XCTest
@testable import RxCode

final class ChromeCookieImporterTests: XCTestCase {
    func testProfilesAreDiscoveredInTheSelectedDataFolder() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        XCTAssertTrue(try ChromeCookieImporter.profiles(in: directory).isEmpty)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }
        XCTAssertTrue(try ChromeCookieImporter.profiles(in: directory).isEmpty)

        let databases = [("Default/Cookies", "Personal"), ("Profile 2/Network/Cookies", "Work")]
        for (path, marker) in databases {
            let file = directory.appending(path: path)
            try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try marker.write(to: file, atomically: true, encoding: .utf8)
        }
        try #"{"profile":{"info_cache":{"Default":{"name":"Personal"},"Profile 2":{"name":"Work"}}}}"#
            .write(to: directory.appending(path: "Local State"), atomically: true, encoding: .utf8)

        let profiles = try ChromeCookieImporter.profiles(in: directory)
        XCTAssertEqual(profiles.map(\.name), ["Personal", "Work"])
        let markers = try profiles.map { try String(contentsOf: $0.cookiesURL, encoding: .utf8) }
        XCTAssertEqual(markers, ["Personal", "Work"])
        XCTAssertTrue(profiles.allSatisfy { $0.dataDirectory == directory })
    }

    func testProfileDiscoveryReportsAReadPermissionError() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o000])
        defer {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? fileManager.removeItem(at: directory)
        }

        XCTAssertThrowsError(try ChromeCookieImporter.profiles(in: directory)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoPermission)
        }
    }

    func testDeniedDatabaseDoesNotRequestKeychainAccess() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertThrowsError(try ChromeCookieImporter.readCookies(at: file, sites: [], now: Date()) {
            XCTFail("Denied database access should stop before Keychain access")
            return Data()
        }) { XCTAssertEqual($0 as? ChromeCookieImportError, .profileDenied) }
    }

    func testDecryptsVersion10ValuesAndDropsHostDigest() throws {
        let key = try ChromeCookieImporter.deriveKey(password: Data("peanuts".utf8))
        let digest = Data(repeating: 0xAB, count: 32)
        let legacy = try encrypt(Data("session=abc".utf8), key: key)
        let current = try encrypt(digest + Data("session=abc".utf8), key: key)

        XCTAssertEqual(ChromeCookieImporter.decrypt(legacy, key: key, stripsDomainDigest: false), "session=abc")
        XCTAssertEqual(ChromeCookieImporter.decrypt(current, key: key, stripsDomainDigest: true), "session=abc")
        XCTAssertNil(ChromeCookieImporter.decrypt(Data("plain".utf8), key: key, stripsDomainDigest: false))
    }

    func testSiteFilterMatchesHostsAndSubdomains() {
        let sites = ChromeCookieImporter.sites(from: "https://GitHub.com/, vercel.com  .example.org")
        XCTAssertEqual(sites, ["github.com", "vercel.com", "example.org"])

        func cookie(_ domain: String) -> ChromeCookie {
            ChromeCookie(domain: domain, path: "/", name: "id", value: "1", expires: nil,
                         isSecure: true, isHTTPOnly: true, sameSite: 1)
        }
        XCTAssertTrue(cookie(".github.com").matches(sites: sites))
        XCTAssertTrue(cookie("api.vercel.com").matches(sites: sites))
        XCTAssertFalse(cookie("notgithub.com").matches(sites: sites))
        XCTAssertTrue(cookie("anything.dev").matches(sites: []))
    }

    func testConvertsChromeTimestampsAndBuildsHTTPCookies() throws {
        // 13_300_000_000_000_000 µs after 1601 is 2022-06-24 (Unix 1_655_526_400).
        let date = ChromeCookieImporter.chromeDate(13_300_000_000_000_000)
        XCTAssertEqual(date.timeIntervalSince1970, 1_655_526_400, accuracy: 1)

        let cookie = ChromeCookie(domain: ".github.com", path: "", name: "user_session", value: "token",
                                  expires: Date(timeIntervalSinceNow: 3600), isSecure: true, isHTTPOnly: true, sameSite: 1)
        let http = try XCTUnwrap(cookie.httpCookie)
        XCTAssertEqual(http.domain, ".github.com")
        XCTAssertEqual(http.path, "/")
        XCTAssertTrue(http.isSecure)
        XCTAssertTrue(http.isHTTPOnly)
        XCTAssertEqual(http.sameSitePolicy, .sameSiteLax)
    }

    func testLiveJournalReportsFilteredExpiredUnreadableAndPartitionedRows() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Cookies")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        let sql = """
            PRAGMA journal_mode = WAL;
            PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE cookies(host_key, name, value, encrypted_value, path, expires_utc, is_secure,
                                 is_httponly, samesite, top_frame_site_key);
            INSERT INTO cookies VALUES
                ('example.test', 'session', 'fixture', X'', '/', 0, 1, 1, 0, ''),
                ('example.test', 'expired', 'fixture', X'', '/', 1, 1, 1, 0, ''),
                ('example.test', 'invalid', '', X'01', '/', 0, 1, 1, 0, ''),
                ('example.test', 'scoped', 'fixture', X'', '/', 0, 1, 1, 0, 'https://other.test'),
                ('other.test', 'different', 'fixture', X'', '/', 0, 1, 1, 0, '');
            """
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + "-wal"))
        let result = try ChromeCookieImporter.readCookies(at: file, sites: ["example.test"], now: Date()) {
            Data(repeating: 0, count: 16)
        }
        XCTAssertEqual(result.matched, 4)
        XCTAssertEqual(result.expired, 1)
        XCTAssertEqual(result.cookies.count, 2)
        XCTAssertEqual(result.cookies.compactMap(\.httpCookie).count, 1)
        let noMatch = try ChromeCookieImporter.readCookies(at: file, sites: ["absent.test"], now: Date()) {
            XCTFail("A zero-match import requested Keychain access")
            return Data()
        }
        XCTAssertEqual(noMatch.matched, 0)
        XCTAssertThrowsError(try ChromeCookieImporter.readCookies(at: file, sites: ["example.test"], now: Date()) {
            throw ChromeCookieImportError.keychainDenied
        }) { XCTAssertEqual($0 as? ChromeCookieImportError, .keychainDenied) }
    }

    func testPolicyAndScopeAreNeverSilentlyWeakened() throws {
        var cookie = ChromeCookie(domain: "example.test", path: "/", name: "id", value: "fixture",
                                  expires: nil, isSecure: true, isHTTPOnly: true, sameSite: 0)
        let hostOnly = try XCTUnwrap(cookie.httpCookie)
        XCTAssertEqual(hostOnly.sameSitePolicy?.rawValue.lowercased(), "none")
        cookie.domain = ".example.test"
        XCTAssertTrue(cookie.matches(sites: ["sub.example.test"]))
        XCTAssertFalse(cookie.preserved(in: hostOnly))
        cookie.isSecure = false
        XCTAssertNil(cookie.httpCookie)
        cookie.sameSite = -1
        XCTAssertEqual(cookie.httpCookie?.sameSitePolicy, .sameSiteLax)
        cookie.sameSite = 9
        XCTAssertNil(cookie.httpCookie)
        cookie.sameSite = 2
        cookie.isPartitioned = true
        XCTAssertNil(cookie.httpCookie)
    }

    @MainActor
    func testCloseDuringReadCancelsImportBeforeWritingToTheOldOrNewStore() async throws {
        let browser = WorkspaceBrowser(engineOverride: .webkit)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let target = browser.addTab(configuration: config)
        let replacement = browser.addTab(configuration: config)
        let started = expectation(description: "Profile read started")
        let resume = DispatchSemaphore(value: 0)
        let task = Task {
            await browser.importChromeCookies(into: target) {
                started.fulfill()
                _ = resume.wait(timeout: .now() + 5)
                let cookie = ChromeCookie(domain: "example.test", path: "/", name: "id", value: "fixture",
                                          expires: nil, isSecure: true, isHTTPOnly: true, sameSite: 1)
                return ChromeCookieReadResult(matched: 1, cookies: [cookie])
            }
        }
        await fulfillment(of: [started], timeout: 3)
        browser.close(target.id)
        resume.signal()
        await task.value
        guard case .failed = browser.cookieImportStatus else { return XCTFail("Missing closed-tab feedback") }
        XCTAssertTrue(browser.selectedTab === replacement)
        let stored = await config.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(stored.isEmpty)
    }

    @MainActor
    func testVerifiesOnlyTheOriginalWebKitStoreAndDoesNotRedirectToSelection() async throws {
        let browser = WorkspaceBrowser(engineOverride: .webkit)
        func makeTab() -> WorkspaceBrowserTab {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            return browser.addTab(configuration: config)
        }
        let target = makeTab()
        let other = makeTab()
        let fixtures = [-1, 0, 1, 2].map { policy in
            ChromeCookie(domain: policy == 1 ? ".example.test" : "example.test", path: "/profile",
                         name: "test\(policy)", value: "fixture", expires: policy == 2 ? nil : Date(timeIntervalSinceNow: 3600),
                         isSecure: true, isHTTPOnly: true, sameSite: policy)
        }
        let input = ChromeCookieReadResult(matched: fixtures.count, cookies: fixtures)
        for _ in 0..<2 {
            await browser.importChromeCookies(into: target) { input }
            guard case .imported(let report) = browser.cookieImportStatus else { return XCTFail("Import failed") }
            XCTAssertEqual(report.verified, 4)
            XCTAssertEqual(report.skipped, 0)
            XCTAssertTrue(browser.selectedTab === other)
            let stored = await target.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            XCTAssertEqual(stored.count, 4)
            XCTAssertTrue(fixtures.allSatisfy { stored.contains(where: $0.preserved(in:)) })
            let unrelated = await other.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            XCTAssertTrue(unrelated.isEmpty)
        }
        browser.close(target.id)
        await browser.importChromeCookies(into: target) {
            XCTFail("A closed tab should not trigger a profile read")
            return input
        }
        guard case .failed = browser.cookieImportStatus else { return XCTFail("Missing closed-tab feedback") }
    }

    private func encrypt(_ plaintext: Data, key: Data) throws -> Data {
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var output = Data(count: plaintext.count + kCCBlockSizeAES128)
        let capacity = output.count
        var length = 0
        let status = output.withUnsafeMutableBytes { out in
            plaintext.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count, iv, input.baseAddress, plaintext.count,
                            out.baseAddress, capacity, &length)
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        return Data("v10".utf8) + output.prefix(length)
    }
}
