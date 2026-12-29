import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@MainActor struct RuntimeFileTransferTests {
    let workspace = RuntimeWorkspace(id: UUID(), path: "/srv/app", branch: nil, revision: nil, dirty: false)

    @Test func linksStayInsideTheirOrigin() throws {
        for path in ["/srv/app-old/photo.png", "/etc/passwd", "../app/a", "notes/../a", "a//b", ".git/config", "", "a\0"] {
            #expect(RuntimeFileReference(machineID: "mac", workspace: workspace, link: .init(path: path)) == nil)
        }
        let base = try #require(URL(string: "rxcode-workspace:/srv/app/docs/"))
        let link = try #require(URL(string: "../main%20file.swift#L14", relativeTo: base)?.absoluteURL)
        let target = try #require(RuntimeFileReference.link(link))
        let reference = try #require(RuntimeFileReference(machineID: "linux", workspace: workspace, link: target))
        #expect(reference.path == "main file.swift")
        #expect(reference.line == 14)
        let fileURL = try #require(URL(string: "file:///srv/app/a.swift:21:3"))
        #expect(RuntimeFileReference.link(fileURL)?.line == 21)
        let short = try #require(URL(string: "main.swift:42:2"))
        #expect(RuntimeFileReference.link(short) == .init(path: "main.swift", line: 42, column: 2))
        #expect(RuntimeFileReference.link(URL(string: "https://example.invalid/file.png")!) == nil)
        #expect(RuntimeMarkdown.links("![](art.png)") == "[art.png](art.png)")
        #expect(!RuntimeMarkdown.links("![image](file:///etc/private)").contains("!["))
        let example = "```md\n![](art.png)\n```"
        #expect(RuntimeMarkdown.links(example) == example)
    }

    @Test func toolFilesRemainBoundToTheOriginalWorkspace() throws {
        var message = ChatMessage(role: .assistant)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(try decoder.decode(ChatMessage.self, from: encoder.encode(message)).runtimeOrigin == nil)
        let origin = ChatMessage.RuntimeOrigin(machineID: "linux", workspaceID: workspace.id)
        message.runtimeOrigin = origin
        var tool = ToolCall(id: "write", name: "Write")
        tool.input = [
            "file_path": .string("docs/Release notes.md"),
            "path": .string("/srv/app-old/file"),
            "changes": .array([
                .object(["path": .string("/srv/app/docs/Release notes.md")]),
                .object(["path": .string("/srv/app/main.swift")]),
                .object(["path": .string("../outside")]),
                .object(["path": .string(".git/config")])
            ])
        ]
        message.appendToolCall(tool)
        let restored = try decoder.decode(ChatMessage.self, from: encoder.encode(message))
        #expect(restored.runtimeOrigin == origin)
        let restoredTool = try #require(restored.toolCalls.first)
        #expect(RuntimeToolRow.links(for: restoredTool, base: RuntimeMarkdown.baseURL(nil)).isEmpty)
        let links = RuntimeToolRow.links(for: restoredTool, base: RuntimeMarkdown.baseURL(workspace))
        #expect(links.allSatisfy { !$0.isFileURL })
        let paths = links.compactMap(RuntimeFileReference.link).compactMap {
            RuntimeFileReference(machineID: origin.machineID, workspace: workspace, link: $0)?.path
        }
        #expect(paths == ["docs/Release notes.md", "main.swift"])
    }

    #if os(macOS)
    @Test func remoteImagesAreLinksInsteadOfLocalFileReads() throws {
        let document = MarkdownTextDocument(text: "![Screenshot](file:///srv/app/photo.png)",
            baseURL: RuntimeMarkdown.baseURL(workspace), style: .rxCodeChat,
            markedRanges: [], striking: false)
        #expect(document.images.isEmpty)
        #expect(document.content.string == "Screenshot")
    }
    #endif

    @Test func separateLegacyDownloadsAreVerifiedAndCleared() async throws {
        let bytes = Data("Hello".utf8)
        let file = try #require(RuntimeFileReference(machineID: "A", workspace: workspace, link: .init(path: "docs/test.md")))
        let other = try #require(RuntimeFileReference(machineID: "B", workspace: workspace, link: .init(path: "docs/test.md")))
        let request: RuntimeFileTransfer.Request = { command in
            guard case .read(file.workspace.id, file.path) = command else { throw RuntimeFailure("Legacy command required") }
            var reply = RuntimeReply()
            reply.data = bytes
            reply.revision = bytes.runtimeDigest
            return reply
        }
        let first = RuntimeFileTransfer(file, request: request)
        let second = RuntimeFileTransfer(other, request: request)
        _ = try await first.prepare(ranges: false)
        _ = try await second.prepare(ranges: false)
        let a = try await first.download { _ in }
        let b = try await second.download { _ in }
        #expect(a != b && a.lastPathComponent == b.lastPathComponent)
        #expect(try await first.source()?.text == "Hello")
        #expect(try await first.source()?.editable == true)
        await first.clear()
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(try Data(contentsOf: b) == bytes)
        await second.clear()
    }

    @Test func resumesAtLastWrittenChunkAfterDisconnect() async throws {
        let limit = RuntimeFileMetadata.maximumChunk
        let bytes = Data(repeating: 0x4f, count: 4 * limit + 10) + Data([0x00, 0x02, 0xff])
        let info = RuntimeFileMetadata(size: Int64(bytes.count), revision: "1", sha256: bytes.runtimeDigest)
        let file = try #require(RuntimeFileReference(machineID: "A", workspace: workspace, link: .init(path: "test.bin")))
        var offsets: [Int] = []
        let transfer = RuntimeFileTransfer(file) { command in
            var reply = RuntimeReply()
            switch command {
            case .fileMetadata(file.workspace.id, file.path): reply.fileMetadata = info
            case .readRange(file.workspace.id, file.path, info.revision, let offset, let count):
                offsets.append(Int(offset))
                if offsets.count == 2 { throw URLError(.networkConnectionLost) }
                reply.data = bytes.subdata(in: Int(offset)..<(Int(offset) + count))
                reply.revision = info.revision
            default: throw RuntimeFailure("Wrong revision or file")
            }
            return reply
        }
        _ = try await transfer.prepare(ranges: true)
        do {
            _ = try await transfer.download { _ in }
            Issue.record("The transport must fail on the second chunk")
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost)
        }
        var completed: [Int64] = []
        let result = try await transfer.download { completed.append($0) }
        #expect(offsets == [0, limit, limit, 2 * limit, 3 * limit, 4 * limit])
        #expect(completed.first == Int64(limit) && completed.last == info.size)
        #expect(try Data(contentsOf: result) == bytes)
        #expect(try await transfer.source() == nil)
        await transfer.clear()
    }

    @Test func cancellationCanResumeAndBadDigestsCannotExport() async throws {
        let file = try #require(RuntimeFileReference(machineID: "A", workspace: workspace, link: .init(path: "test.bin")))
        let metadata = RuntimeFileMetadata(size: 3, revision: "v2", sha256: Data("xyz".utf8).runtimeDigest)
        var calls = 0
        let transfer = RuntimeFileTransfer(file) { command in
            var reply = RuntimeReply()
            switch command {
            case .fileMetadata: reply.fileMetadata = metadata
            case .readRange(_, _, _, 0, 3):
                calls += 1
                if calls == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                reply.data = Data("abc".utf8)
                reply.revision = metadata.revision
            default: throw RuntimeFailure("Unexpected command")
            }
            return reply
        }
        _ = try await transfer.prepare(ranges: true)
        let attempt = Task { try await transfer.download { _ in } }
        do {
            _ = try await attempt.value
            Issue.record("Cancelled downloads must not export")
        } catch is CancellationError {}
        do {
            _ = try await transfer.download { _ in }
            Issue.record("A changed digest must not be accepted")
        } catch let failure as RuntimeFailure {
            #expect(failure.message.contains("match"))
        }
        #expect(calls == 2)
    }
}
