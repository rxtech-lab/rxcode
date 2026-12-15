import Testing
@testable import RxCodeCore

struct MediaToolTests {
    @Test func mediaToolsReachEveryAgentProvider() {
        for capabilities in [CapabilitySet(), AgentProvider.claudeCode.staticCapabilities,
                             AgentProvider.codex.staticCapabilities, AgentProvider.acp.staticCapabilities,
                             AgentProvider.localAgent.staticCapabilities] {
            let names = Set(IDEToolRegistry.tools(for: capabilities).map(\.name))
            #expect(names.isSuperset(of: ["ide__media_models", "ide__generate_media", "ide__pet_draft"]))
        }
    }

    @Test func flowcyDiscoveryAndGenerationSchemas() throws {
        let tools = IDEToolRegistry.tools(for: CapabilitySet())
        let catalog = try #require(tools.first { $0.name == "ide__media_models" })
        #expect(catalog.inputSchema["properties"]?["model"]?["type"] == "string")
        let generate = try #require(tools.first { $0.name == "ide__generate_media" })
        let properties = try #require(generate.inputSchema["properties"])
        let kinds = try #require(properties["kind"]?["enum"]?.arrayValue)
        for kind in ["image", "video", "music", "narration", "audio"] {
            #expect(kinds.contains(.string(kind)))
        }
        #expect(properties["job_id"]?["type"] == "string")
        #expect(properties["options"]?["type"] == "object")
    }

    @Test func onlyImageRequestsUseTheImagePreview() {
        for name in ["ide__generate_media", "mcp__rxcode-ide__ide__generate_media"] {
            #expect(ToolCall(id: "i", name: name, input: ["kind": .string("image")]).isImageGeneration)
            #expect(!ToolCall(id: "v", name: name, input: ["kind": .string("video")]).isImageGeneration)
            #expect(!ToolCall(id: "a", name: name, input: ["kind": .string("audio")]).isImageGeneration)
        }
        #expect(ToolCall(id: "native", name: "imageGeneration").isImageGeneration)
        #expect(!ToolCall(id: "other", name: "imageSearch").isImageGeneration)
    }
}
