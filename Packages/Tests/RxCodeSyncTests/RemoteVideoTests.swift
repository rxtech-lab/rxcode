import Foundation
import Testing
@testable import RxCodeSync

struct RemoteVideoTests {
    @Test func oldPeersOmitVideoFields() throws {
        let id = UUID()
        let plain = RemoteFileResultPayload(clientRequestID: id, path: "/test", name: "test", ok: true, content: "ok")
        let json = try JSONEncoder().encode(plain)
        #expect(!String(decoding: json, as: UTF8.self).contains("video"))
        #expect(try JSONDecoder().decode(RemoteFileResultPayload.self, from: json).video == nil)
        let request = RemoteFileRequestPayload(clientRequestID: id, path: "/test")
        #expect(try JSONDecoder().decode(RemoteFileRequestPayload.self, from: JSONEncoder().encode(request)).videoOffset == nil)
    }

    @Test func downloadsInOrderAndRejectsChangedContent() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(component: "clip.MOV")
        let bytes = Data(repeating: 42, count: RemoteVideoChunk.limit + 5)
        try bytes.write(to: url)
        let first = try RemoteVideoChunk.read(path: url.path, offset: 0, projects: [root.path])
        let last = try RemoteVideoChunk.read(path: url.path, offset: Int64(first.bytes.count), projects: [root.path])
        let transfer = RemoteVideoDownload()
        await #expect(throws: CocoaError.self) { try await transfer.append(last, name: "clip.MOV") }
        #expect(try await transfer.append(first, name: "clip.MOV") == nil)
        let changed = RemoteVideoChunk(offset: last.offset, total: last.total, modified: .distantPast, bytes: last.bytes)
        await #expect(throws: CocoaError.self) { try await transfer.append(changed, name: "clip.MOV") }
        let output = try await transfer.append(last, name: "clip.MOV")
        #expect(try Data(contentsOf: #require(output)) == bytes)
        #expect(throws: CocoaError.self) { try RemoteVideoChunk.read(path: url.path, offset: -1, projects: [root.path]) }
        let nested = root.appending(component: "project")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let symlink = nested.appending(component: "outside.mov")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: url)
        #expect(throws: CocoaError.self) { try RemoteVideoChunk.read(path: symlink.path, offset: 0, projects: [nested.path]) }
    }
}
