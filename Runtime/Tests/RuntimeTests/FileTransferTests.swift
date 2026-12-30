import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

private func link(_ fixture: Fixture, project: UUID) async throws -> URL {
    let root = fixture.root.appendingPathComponent("workspaces/repo")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    _ = try await fixture.runtime.execute(.link(id: project, folder: "repo"))
    return root
}

@Test(arguments: [0, RuntimeFileMetadata.editorLimit, RuntimeFileMetadata.editorLimit + 55_012])
func rangeReadsKeepOriginalBytes(size: Int) async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let project = UUID()
    let folder = try await link(fixture, project: project)
    let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 / 7) })
    try bytes.write(to: folder.appendingPathComponent("data"))
    let read = RuntimeCommand.read(project, path: "data")
    if size <= RuntimeFileMetadata.editorLimit {
        #expect(try await fixture.runtime.execute(read).data == bytes)
    } else {
        await #expect(throws: RuntimeFailure.self) { try await fixture.runtime.execute(read) }
    }
    let metadata = RuntimeCommand.fileMetadata(project, path: "data")
    let info = try #require(try await fixture.runtime.execute(metadata).fileMetadata)
    #expect(info.size == Int64(size))
    #expect(info.sha256 == bytes.runtimeDigest)
    let restored = try Runtime(root: fixture.root)
    var result = Data()
    while result.count < size {
        let count = min(RuntimeFileMetadata.maximumChunk, size - result.count)
        let request = RuntimeCommand.readRange(
            project, path: "data", revision: info.revision, offset: Int64(result.count), count: count)
        let reply = try await restored.execute(request)
        #expect(reply.revision == info.revision)
        let part = try #require(reply.data)
        try #require(part.count == count)
        result.append(part)
    }
    #expect(result == bytes)
}

@Test func rangeReadsEnforcePermissionsPathsAndRevisions() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let project = UUID()
    let phone = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(phone.id, setup: UUID())
    let folder = try await link(fixture, project: project)
    let file = folder.appendingPathComponent("a")
    try Data("abc".utf8).write(to: file)
    _ = try await fixture.runtime.execute(.grant(phone.id, [.status, .projects]))
    var status = try #require(try await fixture.send(.status, from: phone).status)
    #expect(status.allows(.fileRanges) && !status.allows(.modifyProjects))
    status.capabilities = nil
    #expect(!status.supports(.fileRanges))
    let metadata = RuntimeCommand.fileMetadata(project, path: "a")
    let info = try #require(try await fixture.send(metadata, from: phone).fileMetadata)
    func range(_ offset: Int64, _ count: Int, path: String = "a") -> RuntimeCommand {
        .readRange(project, path: path, revision: info.revision, offset: offset, count: count)
    }
    #expect(!metadata.mutates && !range(0, 1).mutates)
    #expect(try await fixture.send(range(1, 2), from: phone).data == Data("bc".utf8))
    for bad in [range(-1, 1), range(0, 0), range(0, -1), range(.max, 1), range(0, .max), range(2, 2)] {
        #expect(try await fixture.send(bad, from: phone).error != nil)
    }
    _ = try await fixture.runtime.execute(.grant(phone.id, [.status, .modify]))
    #expect(try await fixture.send(metadata, from: phone).error != nil)
    #expect(try await fixture.send(range(0, 1), from: phone).error != nil)
    _ = try await fixture.runtime.execute(.grant(phone.id, [.projects]))
    try Data("xyz".utf8).write(to: file, options: .atomic)
    #expect(try await fixture.send(range(0, 1), from: phone).error != nil)
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: file)
    try FileManager.default.linkItem(at: file, to: folder.appendingPathComponent("hard"))
    for path in ["", ".git/config", "/a", "../repo/a", "link", "hard", "a", "a\0"] {
        #expect(try await fixture.send(.fileMetadata(project, path: path), from: phone).error != nil)
        #expect(try await fixture.send(range(0, 1, path: path), from: phone).error != nil)
    }
}

@Test func directDownloadsRequireAuthorizedLargeFileMetadataAndRecheckEachRange() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let project = UUID()
    let device = RuntimeIdentity()
    let host = fixture.runtime
    let url = "http://1.1.1.1:38151/runtime"
    _ = try await host.bootstrap(device.id, setup: UUID())
    let folder = try await link(fixture, project: project)
    let file = folder.appendingPathComponent("video")
    let data = Data(repeating: 42, count: RuntimeFileMetadata.attachmentLimit)
    try data.write(to: file)
    let command = RuntimeCommand.fileMetadata(project, path: "video")

    func send(_ command: RuntimeCommand, rangesOnly: Bool = false) async throws -> RuntimeReply {
        let id = UUID()
        let request = try device.seal(command, to: host.identity.id, request: id)
        let result = try await host.respond(to: request, downloadURL: url, rangesOnly: rangesOnly)
        let reply = try device.open(result.envelope, as: RuntimeReply.self)
        #expect(reply.id == id)
        #expect(result.offerDownload == (reply.body.fileMetadata?.downloadURL != nil))
        return reply.body
    }

    let exact = try #require(try await send(command).fileMetadata)
    #expect(exact.downloadURL == nil)
    try (data + Data([7])).write(to: file)
    let info = try #require(try await send(command).fileMetadata)
    #expect(info.downloadURL == url)
    #expect(try await fixture.send(command, from: device).fileMetadata?.downloadURL == nil)
    let range = RuntimeCommand.readRange(project, path: "video", revision: info.revision, offset: info.size - 1, count: 1)
    #expect(try await send(range, rangesOnly: true).data == Data([7]))
    for other in [command, .status, .delete(project, path: "video", revision: info.sha256)] {
        await #expect(throws: RuntimeFailure.self) { try await send(other, rangesOnly: true) }
    }
    #expect(FileManager.default.fileExists(atPath: file.path))
    _ = try await host.execute(.grant(device.id, [.status]))
    #expect(try await send(command).fileMetadata == nil)
    #expect(try await send(range, rangesOnly: true).error == "Device lacks permission")
    _ = try await host.execute(.revoke(device.id))
    await #expect(throws: RuntimeFailure.self) { try await send(range, rangesOnly: true) }
}
