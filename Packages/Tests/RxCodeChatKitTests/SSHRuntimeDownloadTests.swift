#if os(macOS)
    import Foundation
    import Testing
    @testable import RxCodeChatKit

    @MainActor
    struct SSHRuntimeDownloadTests {
        private func session() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ArchiveFixture.self]
            config.timeoutIntervalForResource = 5
            return URLSession(configuration: config)
        }

        @Test func reportsFinalSizeEvenForFastDownloads() async throws {
            let session = session()
            defer { session.invalidateAndCancel() }
            let url = try #require(URL(string: "https://example.test/archive"))
            var counts: [Int] = []
            let archive = try await SSHRuntimeDownload.archive(from: url, session: session) { counts.append($0) }
            #expect(archive == Data("archive".utf8))
            #expect(counts.last == archive.count)
        }

        @Test func canCancelDuringTransfer() async throws {
            let session = session()
            defer { session.invalidateAndCancel() }
            let url = try #require(URL(string: "https://example.test/partial"))
            let (samples, sink) = AsyncStream<Int>.makeStream()
            let download = Task {
                defer { sink.finish() }
                return try await SSHRuntimeDownload.archive(from: url, session: session) { sink.yield($0) }
            }
            var iterator = samples.makeAsyncIterator()
            let sample = await iterator.next()
            download.cancel()
            #expect(sample != nil)
            await #expect(throws: CancellationError.self) { try await download.value }
        }
    }

    private final class ArchiveFixture: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            guard let url = request.url else { return }
            let response = URLResponse(url: url, mimeType: "application/octet-stream",
                                       expectedContentLength: 7, textEncodingName: nil)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("arc".utf8))
            if url.lastPathComponent == "partial" { return }
            client?.urlProtocol(self, didLoad: Data("hive".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
#endif
