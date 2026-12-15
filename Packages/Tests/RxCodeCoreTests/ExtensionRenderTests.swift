import Foundation
import Testing
import RxCodeCore

@Suite struct ExtensionRenderTests {
    @Test func validateToolContracts() throws {
        let data = Data(#"""
        {"id":"org.example.tools","name":"Tools","version":"1.0.0","pluginAPI":"2.0",
         "readme":"README.md","permissions":[],"architectures":["arm64"],
         "contributes":{"tools":[{"name":"inspect","description":"Inspect an entry.","handler":"service",
          "inputSchema":{"type":"object","additionalProperties":false,"properties":{"entry":{"type":"string","description":"Entry"}},"required":["entry"]},
          "requiredPermissions":["project.read"]}]}}
        """#.utf8)
        let manifest = try JSONDecoder().decode(ExtensionManifest.self, from: data)
        try manifest.validate()
        let tool = try #require(manifest.contributes.tools?.first)
        #expect(tool.qualifiedName(extensionID: manifest.id) == "ide__x_org_example_tools__inspect")
        #expect(tool.accepts(["entry":"src/index.tsx"]))
        #expect(!tool.accepts(["entry":"src/index.tsx","extra":"value"]))
        #expect(!tool.accepts(["entry":""]))
        #expect(!tool.accepts([:]))
        for change in [("project.read", "disk.read"), ("service", "motionSwiftRender"), ("false", "true")] {
            let invalid = String(decoding: data, as: UTF8.self).replacingOccurrences(of: change.0, with: change.1)
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(ExtensionManifest.self, from: Data(invalid.utf8)).validate()
            }
        }
    }

    @Test func outputConfinementAndReplacement() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let destination = root.appending(path: "sample.mp4")
        try Data("old".utf8).write(to: destination)
        try Data("source".utf8).write(to: root.appending(path: "entry.tsx"))
        try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: root)
        try fm.createSymbolicLink(at: root.appending(path: "linked.mp4"), withDestinationURL: destination)
        for path in ["/abs.mp4", "../escape.mp4", "link/out.mp4", "linked.mp4", "output.txt", ".git/out.mp4"] {
            #expect(throws: (any Error).self) { _ = try ExtensionRenderOutput(root: root, output: path) }
        }
        let cancelled = try ExtensionRenderOutput(root: root, output: "sample.mp4")
        #expect(throws: (any Error).self) { try cancelled.prepare(entry: "link/entry.tsx") }
        try Data("partial".utf8).write(to: cancelled.video)
        try cancelled.clean()
        #expect(try Data(contentsOf: destination) == Data("old".utf8))
        let successful = try ExtensionRenderOutput(root: root, output: "sample.mp4")
        try successful.prepare(entry: "entry.tsx")
        try Data("finished".utf8).write(to: successful.video)
        try successful.commit()
        try successful.clean()
        #expect(try Data(contentsOf: destination) == Data("finished".utf8))
        #expect(!fm.fileExists(atPath: successful.directory.path))
    }
}
