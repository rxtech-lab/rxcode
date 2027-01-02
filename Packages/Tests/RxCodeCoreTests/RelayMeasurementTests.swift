import Foundation
import Testing
@testable import RxCodeCore

struct RelayMeasurementTests {
    @Test func preservesPrefixAndRemovesCredentialsAndSocketSuffix() throws {
        for path in ["/team/ws/", "/team", "/team/"] {
            let relay = try #require(URL(string: "wss://relay.test:88\(path)?pubkey=private#token"))
            #expect(RelayMeasurement.healthURL(relay)?.absoluteString == "https://relay.test:88/team/healthz")
        }
        #expect(RelayMeasurement.healthURL(URL(string: "ws://localhost/ws")!)?.absoluteString == "http://localhost/healthz")
        #expect(RelayMeasurement.healthURL(URL(string: "file:///ws")!) == nil)
        #expect(RelayMeasurement.healthURL(URL(string: "ws://user:pass@relay.test")!) == nil)
    }

    @Test func availabilityIsIndependent() {
        #expect(RelayMeasurement().summary == "Region unavailable · Latency unavailable")
        #expect(RelayMeasurement(region: "unknown", elapsed: .milliseconds(24)).summary == "Region unavailable · 24 ms")
        #expect(RelayMeasurement(region: "us-west-2").summary == "United States (us-west-2) · Latency unavailable")
        #expect(RelayMeasurement(region: "  Singapore  ", elapsed: .microseconds(150)).summary == "Singapore · <1 ms")
        #expect(RelayMeasurement(region: "Paris\nInvalid", elapsed: .seconds(-1)) == RelayMeasurement())
    }
}

private final class RelayHealthFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let code = url.host == "failed.test" ? 503 : 200
        let body: String
        switch url.host {
        case "old.test": body = #"{"ok":true}"#
        case "down.test": body = #"{"ok":false,"region":"Singapore"}"#
        case "invalid.test": body = "<html>Login</html>"
        default: body = #"{"ok":true,"region":"Singapore"}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension RelayMeasurementTests {
    @Test func endpointChecksRejectUnhealthyResponsesButKeepLegacyTiming() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RelayHealthFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for host in ["down", "invalid", "failed"] {
            let check = await RelayMeasurement.checkEndpoint(URL(string: "wss://\(host).test/ws")!, session: session)
            #expect(check == RelayMeasurement())
        }
        let old = await RelayMeasurement.checkEndpoint(URL(string: "wss://old.test/ws")!, session: session)
        #expect(old.milliseconds != nil && old.region == nil)
        let current = await RelayMeasurement.checkEndpoint(URL(string: "wss://current.test/ws")!, session: session)
        #expect(current.milliseconds != nil && current.region == "Singapore")
    }
}
