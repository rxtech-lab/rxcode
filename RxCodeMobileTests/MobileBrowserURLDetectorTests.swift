import RxCodeSync
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileBrowserURLDetectorTests: XCTestCase {
    func testRunBookmarksAreNotSuggestedAsMobileDestinations() {
        let bookmark = "http://shop-main-web-12345678.localhost:17890/"
        XCTAssertNil(MobileBrowserURLDetector.detect(in: [bookmark]))
        XCTAssertNil(MobileBrowserURLDetector.detect(in: ["http://Shop-Cart.Localhost:17890/path"]))
        let publicLink = "https://example.com/docs"
        XCTAssertEqual(MobileBrowserURLDetector.detect(in: [publicLink, bookmark])?.absoluteString, publicLink)
    }

    func testDirectServiceStillUsesPairedBrowserProxy() throws {
        let direct = "http://127.0.0.1:41001/cart?q=red%20hat"
        let texts = [direct, "http://shop-cart-web-12345678.localhost:17890/"]
        let target = try XCTUnwrap(MobileBrowserURLDetector.detect(in: texts))
        XCTAssertEqual(target.absoluteString, direct)
        let proxy = MobileWebProxyInfo(host: "192.0.2.10", port: 19920, username: "rxcode", password: "fixture")
        let bootstrap = MobileBrowserURLDetector.desktopProxyBootstrapURL(for: target, proxyInfo: proxy)
        XCTAssertEqual(bootstrap.host, proxy.host)
        XCTAssertEqual(bootstrap.port, proxy.port)
        XCTAssertEqual(bootstrap.path, "/__rxcode_browser")
        let items = URLComponents(url: bootstrap, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first(where: { $0.name == "token" })?.value, proxy.password)
        XCTAssertEqual(MobileBrowserURLDetector.userFacingURL(
            for: bootstrap, currentDisplayURL: nil, proxyInfo: proxy
        ), target)
    }
}
