import RxCodeCore
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentFilePreviewTests: XCTestCase {
    func testCachedPairedMarkdownUsesOriginalFileForSharing() async throws {
        let name = "Notes.MD"
        let text = "# Notes\n\n**Ready**"
        let bytes = try XCTUnwrap(text.data(using: .utf16))
        let transfer = AgentFileTransfer(ticket: UUID().uuidString, key: Data(), size: bytes.count,
                                         filename: name, expiresAt: .distantPast)
        let folder = URL.cachesDirectory.appending(path: "AgentFiles/\(transfer.ticket)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: name)
        try bytes.write(to: file)
        let attachment = AttachmentInfo(name: name, path: "/project/Notes.MD", type: "file", transfer: transfer)
        let cached = try await MobileChatTranscript.downloadSentFile(attachment)
        let preview = try await MobileAgentFilePreview.open(cached, filename: name)
        XCTAssertEqual(preview.markdown?.text, text)
        XCTAssertEqual(preview.markdown?.url, file)
        XCTAssertNil(preview.quickLook)
    }

    func testCloudMarkdownUsesOriginalNameOrContentType() async throws {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("# Notes".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        for (name, type) in [("Notes.markdown", "text/plain"), ("Notes.mdown", "application/octet-stream"),
                             ("Notes", "text/markdown; charset=utf-8")] {
            let preview = try await MobileAgentFilePreview.open(file, filename: name, contentType: type)
            XCTAssertEqual(preview.markdown?.name, name)
            XCTAssertEqual(preview.markdown?.text, "# Notes")
            XCTAssertNil(preview.quickLook)
        }
    }

    func testVideoRoutesByOriginalFilenameOrMIMEWithoutLoadingFile() async throws {
        let url = URL.temporaryDirectory.appending(path: "cached")
        for (name, mime) in [("Movie.MOV", "application/octet-stream"), ("Clip", "video/mp4; codecs=avc1")] {
            let preview = try await MobileAgentFilePreview.open(url, filename: name, contentType: mime)
            XCTAssertEqual(preview.video?.url, url)
            XCTAssertEqual(preview.video?.name, name)
            XCTAssertNil(preview.quickLook)
            XCTAssertNil(preview.markdown)
        }
    }

    func testOtherFilesGoToQuickLookWithoutReadingContents() async throws {
        for name in ["Notes.txt", "Report.pdf", "Photo.png"] {
            let url = URL.temporaryDirectory.appending(path: name)
            let preview = try await MobileAgentFilePreview.open(url, filename: name)
            XCTAssertEqual(preview.quickLook, url)
            XCTAssertNil(preview.markdown)
        }
    }
}
