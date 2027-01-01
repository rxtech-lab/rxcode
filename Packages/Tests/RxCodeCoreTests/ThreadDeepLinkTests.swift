import Foundation
import Testing
@testable import RxCodeCore

struct ThreadDeepLinkTests {
    @Test func markdownLinkRoundTripsAnOpaqueSessionID() throws {
        let target = ThreadDeepLink(sessionID: "acp/session #(build)?id=a&name=你好", projectID: UUID())
        #expect(target.url.scheme == "flowcy")
        let saved = target.url.absoluteString.replacingOccurrences(of: "flowcy:", with: "rxcode:")
        #expect(URL(string: saved).flatMap(ThreadDeepLink.init) == target)
        let markdown = "[Review approval](\(target.url.absoluteString))"
        let text = try AttributedString(markdown: markdown)

        #expect(text.runs.compactMap(\.link).compactMap(ThreadDeepLink.init) == [target])
    }

    @Test func rejectsMissingAmbiguousAndUnrelatedRoutes() {
        let project = UUID().uuidString
        let urls = [
            "flowcy://thread/open?projectId=\(project)",
            "flowcy://thread/open?sessionId=&projectId=\(project)",
            "flowcy://thread/open?sessionId=a&sessionId=b&projectId=\(project)",
            "flowcy://thread/open?sessionId=a&projectId=invalid",
            "flowcy://thread/approve?sessionId=a&projectId=\(project)",
            "https://thread/open?sessionId=a&projectId=\(project)",
        ]
        for url in urls {
            #expect(URL(string: url).flatMap(ThreadDeepLink.init) == nil)
        }
    }
}
