import Foundation
import Testing
@testable import RxCodeCore

struct SkillMarketplaceClientTests {
    private let source = MarketplaceSource(owner: "test", repo: "skills", ref: "stable")

    private func bundle(_ paths: [String]) -> MarketplacePlugin {
        MarketplacePlugin(
            name: "release", description: "Description only", author: "RxLab",
            category: "custom", homepage: "", marketplace: "tools", marketplaceSource: source,
            sourceType: .skillsBundle, skillPaths: paths
        )
    }

    @Test func sharedCatalogLoadsCuratedSkillsAndCustomSources() async throws {
        let client = SkillMarketplaceClient { request in
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
            switch request.url?.path {
            case "/repos/openai/skills/contents/skills/.curated":
                return Data(#"[{"name":"review","type":"dir"}]"#.utf8)
            case "/openai/skills/main/skills/.curated/review/SKILL.md":
                return Data("---\nname: review\ndescription: 'Review code'\n---\nInstructions".utf8)
            case "/anthropics/skills/main/.claude-plugin/marketplace.json":
                return Data(#"{"name":"builtIn","plugins":[{"name":"audit","skills":["./skills/audit"]}]}"#.utf8)
            case "/test/skills/stable/.claude-plugin/marketplace.json":
                return Data(#"{"name":"tools","plugins":[{"name":"release","skills":["./skills/sign"]}]}"#.utf8)
            default:
                return Data(#"{"name":"empty","plugins":[]}"#.utf8)
            }
        }
        let catalog = await client.fetchCatalog(customSources: [.init(source: source)], forceRefresh: true)
        #expect(catalog.map(\.id) == ["builtIn/audit", "openai-skills-curated/review", "tools/release"])
        #expect(catalog.first?.category == "agent-skills")
        #expect(catalog.first(where: { $0.name == "review" })?.description == "Review code")
        #expect(catalog.last?.catalogName == "sign (release)")
    }

    @Test func downloadsEverySkillInManifestOrder() async throws {
        let client = SkillMarketplaceClient { request in
            switch request.url?.path {
            case "/test/skills/stable/skills/sign/SKILL.md": return Data("Sign the app.".utf8)
            case "/test/skills/stable/skills/publish/SKILL.md": return Data("Publish the release.".utf8)
            default: throw URLError(.fileDoesNotExist)
            }
        }
        let text = try await client.instructions(for: bundle(["./skills/sign/", "./skills/publish"]))
        #expect(text == "Sign the app.\n\nPublish the release.")
        await #expect(throws: SkillMarketplaceClient.InstructionError.unavailable("./skills/missing")) {
            try await client.instructions(for: bundle(["./skills/sign", "./skills/missing"]))
        }
    }

    @Test func discoversSkillsInRepositoryLocalPlugin() async throws {
        let client = SkillMarketplaceClient { request in
            switch request.url?.path {
            case "/repos/test/skills/contents/plugins/notes/skills":
                #expect(request.url?.query == "ref=stable")
                return Data(#"[{"name":"format","type":"dir"},{"name":"README.md","type":"file"}]"#.utf8)
            case "/test/skills/stable/plugins/notes/skills/format/SKILL.md":
                return Data("Format the notes.".utf8)
            default: throw URLError(.fileDoesNotExist)
            }
        }
        let manifest = #"{"name":"tools","plugins":[{"name":"notes","source":"./plugins/notes"}]}"#
        let catalog = client.parseMarketplaceCatalog(data: Data(manifest.utf8), source: source, defaultCategory: "custom")
        let plugin = try #require(catalog.first)
        let text = try await client.instructions(for: plugin)
        #expect(text == "Format the notes.")
    }

    @Test func rejectsMissingEmptyAndOversizedInstructions() async {
        let client = SkillMarketplaceClient { request in
            if request.url?.path.hasSuffix("/empty/SKILL.md") == true { return Data(" \n".utf8) }
            return Data(String(repeating: "é", count: 16_000).utf8)
        }
        await #expect(throws: SkillMarketplaceClient.InstructionError.unsupported) {
            try await client.instructions(for: bundle([]))
        }
        await #expect(throws: SkillMarketplaceClient.InstructionError.unavailable("empty")) {
            try await client.instructions(for: bundle(["empty"]))
        }
        await #expect(throws: SkillMarketplaceClient.InstructionError.tooLarge) {
            try await client.instructions(for: bundle(["one", "two"]))
        }
    }
}
