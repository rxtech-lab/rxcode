import Testing
@testable import RxCodeCore

struct MarketplacePluginTests {
    private func plugin(_ paths: [String], type: MarketplacePlugin.SourceType = .skillsBundle) -> MarketplacePlugin {
        MarketplacePlugin(name: "macos-release", description: "Publish a Mac app", author: "RxLab",
                          category: "custom", homepage: "", marketplace: "rxlab-agent-skills",
                          sourceType: type, skillPaths: paths)
    }

    @Test func matchesSkillAndExistingCatalogFields() {
        let release = plugin(["./skills/sparkle-github-release/"])
        for query in ["sparkle-github-release", " Sparkle  GitHub release ", "macos-release",
                      "publish a mac", "RXLAB", "custom", ""] {
            #expect(release.matchesSearch(query))
        }
        #expect(!release.matchesSearch("ios-release"))
        #expect(release.installCommand == "Install macos-release from rxlab-agent-skills")
    }

    @Test func keepsBundleNameWhenThereIsNoSingleAlias() {
        let bundle = plugin(["./skills/sign", "./skills/publish"])
        #expect(bundle.catalogName == bundle.name)
        #expect(bundle.matchesSearch("sign"))
        #expect(bundle.matchesSearch("publish"))
        for entry in [plugin([]), plugin(["./"]), plugin(["./skills/macos-release"]),
                      plugin(["skills/.curated/another-name"], type: .agentSkill)] {
            #expect(entry.catalogName == entry.name)
        }
    }
}
