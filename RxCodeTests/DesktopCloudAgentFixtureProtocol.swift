import AppKit
import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

nonisolated final class DesktopCloudAgentFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let data: Data
        if url.path.hasSuffix("/contacts") {
            status = 200
            let body = """
            {
              "contacts": [
                {"id":"research","name":"Researcher","slug":"researcher","bio":"Finds and summarizes source material.",
                 "instructions":"Research the release.","status":"active","tag":"Cloud","initials":"RE","avatarStatus":"ready",
                 "directConversationId":"dm-research","flowcyToolsEnabled":true,
                 "mailbox":{"address":"researcher@agents.example","status":"active"}},
                {"id":"edit","name":"Editor","slug":"editor","bio":"Reviews drafts for clarity and consistency.",
                 "instructions":"Edit the release notes.","status":"active","tag":"Cloud","initials":"ED","avatarStatus":"failed",
                 "avatarError":"Portrait generation failed."}
              ],
              "groups": [
                {"id":"release","kind":"group","title":"Release Group","lastSeq":0,"lastReadSeq":0,"maxExchangeTurns":6,
                 "members":[
                   {"memberType":"agent","memberId":"research","memberKey":"agent:research","role":"member","name":"Researcher"},
                   {"memberType":"agent","memberId":"edit","memberKey":"agent:edit","role":"member","name":"Editor"}
                 ],"createdAt":"2026-12-11T00:00:00Z","updatedAt":"2026-12-11T00:00:00Z"}
              ],
              "directConversations":[
                {"id":"dm-archived","kind":"direct","title":"Researcher","lastSeq":3,"lastReadSeq":0,"maxExchangeTurns":6,
                 "members":[
                   {"memberType":"agent","memberId":"old","memberKey":"agent:old","role":"member","name":"Researcher","status":"archived"}
                 ],"createdAt":"2026-12-11T00:00:00Z","updatedAt":"2026-12-11T00:00:00Z"},
                {"id":"dm-research","kind":"direct","title":null,"lastSeq":0,"lastReadSeq":0,"maxExchangeTurns":6,
                 "members":[
                   {"memberType":"agent","memberId":"research","memberKey":"agent:research","role":"member","name":"Researcher"}
                 ],"createdAt":"2026-12-11T00:00:00Z","updatedAt":"2026-12-11T00:00:00Z"}
              ]
            }
            """
            data = Data(body.utf8)
        } else if url.path.hasSuffix("/mcp-marketplace") {
            status = 200
            data = Data("""
                {"items":[
                  {"id":"documents","slug":"documents","title":"Documents","publisher":"Workspace","transport":"http","authType":"oauth",
                   "description":"Search shared documents, read pages and list folders."},
                  {"id":"tracker","slug":"tracker","title":"Issue tracker","transport":"http","authType":"api_key"},
                  {"id":"notes","slug":"notes","title":"Notion","category":"Productivity","transport":"http","authType":"oauth"},
                  {"id":"design","slug":"design","title":"Figma","category":"Design","transport":"http","authType":"oauth"},
                  {"id":"code","slug":"code","title":"GitHub","category":"Developer Tools","transport":"http","authType":"bearer"}]}
                """.utf8)
        } else if url.path.hasSuffix("/mcp-connections") {
            status = 200
            data = Data("""
                {"connections":[
                  {"id":"docs","marketplaceEntryId":"documents","label":"Team documents","status":"connected",
                   "discoveredTools":[{"name":"search"},{"name":"read"},{"name":"list"}]},
                  {"id":"issues","marketplaceEntryId":"tracker","label":"Issue tracker","status":"connected",
                   "discoveredTools":[{"name":"list"},{"name":"create"}]}]}
                """.utf8)
        } else if url.path.hasSuffix("/mcp-grants") {
            status = 200
            data = Data("""
                {"grants":[{"connection":{"id":"docs","label":"Team documents","status":"connected"},
                "entry":{"id":"documents","title":"Documents","slug":"documents"},
                "grant":{"id":"grant","connectionId":"docs","enabled":true}}]}
                """.utf8)
        } else if url.host == "empty-inbox.example", url.path.contains("/local-agents/") {
            status = 200
            data = Data("""
                {"domain":"assistant.example","mailbox":{"agentId":"bello","id":"bello-inbox","localPart":"bello",
                 "domain":"assistant.example","address":"bello@assistant.example","status":"active"}}
                """.utf8)
        } else if url.path.hasSuffix("/bello/emails") {
            status = 200
            data = Data(#"{"emails":[]}"#.utf8)
        } else if url.path.hasSuffix("/edit/mailbox") || url.path.contains("/local-agents/") {
            status = 200
            data = Data("""
                {"domain":"agents.example","mailbox":{"agentId":"edit","id":"editor-inbox","localPart":"editor",
                 "domain":"agents.example","address":"editor@agents.example","status":"active"}}
                """.utf8)
        } else if url.path.hasSuffix("/edit/emails") {
            status = 200
            data = Data("""
                {"emails":[
                  {"id":"reply","direction":"outbound","fromAddress":"editor@agents.example","toAddresses":["team@example.org"],
                   "subject":"Re: Release notes","status":"sent","createdAt":"2026-12-11T10:30:00Z"},
                  {"id":"draft","direction":"inbound","fromAddress":"team@example.org","toAddresses":["editor@agents.example"],
                   "subject":"Release notes","status":"received","createdAt":"2026-12-11T10:00:00Z"}]}
                """.utf8)
        } else if url.path.hasSuffix("/research/mailbox") {
            status = 200
            data = Data(#"{"domain":"agents.example","mailbox":null}"#.utf8)
        } else if url.path.hasSuffix("/research/emails") {
            status = 200
            data = Data(#"{"emails":[]}"#.utf8)
        } else if url.path.hasSuffix("/events") {
            status = 200
            data = Data("""
                {"settings":{"sources":["github_pull_request","webhook"],"autoReplyToEmail":false,
                 "intervalMinutes":15,"hasWebhookToken":true}}
                """.utf8)
        } else if url.path.hasSuffix("/setup") {
            status = 200
            data = Data("""
                {"steps":[
                {"id":"profile","title":"Role & instructions","description":"Tell Researcher what it's responsible for and how to work.",
                "state":"done","statusLabel":"Done","action":"View","destination":"profile"},
                {"id":"email","title":"Email address","description":"Give Researcher its own inbox so people and services can reach it.",
                "state":"todo","statusLabel":"To do","action":"Claim address","destination":"mailbox","canSkip":true},
                {"id":"tools","title":"Tools","description":"Manage built-in Flowcy tools and connected MCP servers.",
                "state":"done","statusLabel":"Done","action":"View","destination":"tools","optional":true},
                {"id":"portrait","title":"Portrait","description":"Create an animated avatar for Researcher.",
                "state":"waiting","statusLabel":"Generating…","action":"View","destination":"avatar","optional":true}],
                "summary":{"completed":2,"total":4,"remaining":1,"nextStepId":"email"}}
                """.utf8)
        } else if url.host == "review-fixture.example", url.path.hasSuffix("/avatar/status") {
            status = 200
            data = Data("""
                {"agent":{"id":"research","name":"Researcher","slug":"researcher","instructions":"",
                "status":"active","tag":"Cloud","initials":"RE","avatarStatus":"ready"},
                "history":[{"id":"design","status":"succeeded","stage":"ready","title":"Avatar design","isCurrent":false,
                "designPlan":["idle","working","thinking","wave","custom-guitar"],"storageKey":"preview",
                "prompt":"A friendly research assistant with a blue scarf."}]}
                """.utf8)
        } else if url.path.hasSuffix("/avatar/status") {
            status = 200
            let run = #"{"id":"job","status":"pending","stage":"generating","title":"Generating four poses","isCurrent":false,"poses":["idle","working","thinking","wave"],"livePoses":{"idle":{"sheetUrl":"/avatar?key=sample","columns":1,"rows":1,"frameCount":1,"frameDurationMs":180}},"prompt":"A friendly research assistant with a blue scarf."}"#
            data = Data("""
                {"agent":{"id":"research","name":"Researcher","slug":"researcher","instructions":"Research the release.",
                "status":"active","tag":"Cloud","initials":"RE","avatarStatus":"generating"},
                "activeGeneration":\(run),"history":[\(run)],
                "stickerPack":{"poses":{"idle":{"sheetUrl":"/avatar?key=sample","columns":1,"rows":1,
                "frameCount":1,"frameDurationMs":180}}}}
                """.utf8)
        } else if url.path.hasSuffix("/avatar") {
            status = 200
            if let frame = PetLookThumbnail.frames(PetCharacter.preset("cat"), animated: false)?.first,
               let png = NSBitmapImageRep(cgImage: frame).representation(using: .png, properties: [:]) {
                data = png
            } else {
                data = Self.makeFixtureAvatarPNG()
            }
        } else if url.path.hasSuffix("/models") {
            status = 200
            data = Data(#"{"models":[{"id":"openai/gpt-5","name":"GPT-5","provider":"OpenAI"}]}"#.utf8)
        } else {
            status = 404
            data = Data("{}".utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func makeFixtureAvatarPNG() -> Data {
        let size = 64
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            NSColor(calibratedRed: 0.25, green: 0.56, blue: 0.78, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: size, height: size).fill()
            NSColor(calibratedRed: 0.96, green: 0.85, blue: 0.72, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 16, y: 20, width: 32, height: 32)).fill()
            NSColor(calibratedRed: 0.18, green: 0.22, blue: 0.30, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 24, y: 36, width: 5, height: 5)).fill()
            NSBezierPath(ovalIn: NSRect(x: 35, y: 36, width: 5, height: 5)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }
}
