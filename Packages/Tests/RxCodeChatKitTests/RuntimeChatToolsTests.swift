import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeChatToolsTests {
    @Test func deliveredCallsUseTheSameProjectionAsDesktop() throws {
        var submission = RuntimeSubmission(agent: UUID(), provider: .codex, prompt: "Check")
        submission.agentTools = true
        var run = RuntimeRun(submission: submission)
        run.phase = .running
        var message = RuntimeRun.Event(id: 1, kind: .text, text: "Done")
        message.delivery = .init(tool: AgentMessagingTool.Kind.text.rawValue, arguments: ["text": "Done"])
        var reaction = RuntimeRun.Event(id: 2, kind: .text, text: "")
        reaction.delivery = .init(tool: AgentMessagingTool.Kind.tapback.rawValue, arguments: ["reaction": "like", "message": "Check"])
        var photo = RuntimeRun.Event(id: 3, kind: .text, text: "test.png")
        let file = RuntimeAgentDelivery.File(id: UUID(), name: "test.png", size: 3, digest: "123")
        photo.delivery = .init(tool: AgentMessagingTool.Kind.image.rawValue, arguments: [:], files: [file])
        run.events = [message, reaction, photo]
        let url = URL(fileURLWithPath: "/example/test.png")
        let messages = RuntimeRun.agentTranscript([run], pending: nil, sendingAt: nil, files: [file.id: url])
        let rendered = try #require(AgentConversationProjection.visibleMessages(messages).last)
        #expect(rendered.content.contains("Done"))
        #expect(rendered.content.contains("Liked"))
        #expect(rendered.attachmentPaths.map(\.path) == [url.path])
        var legacy = RuntimeRun(submission: .init(agent: submission.agent, provider: .codex, prompt: "Continue"))
        legacy.events = [.init(id: 1, kind: .text, text: "Legacy response")]
        legacy.phase = .completed
        #expect(AgentConversationProjection.visibleMessages(messages + legacy.agentMessages).last?.content == "Legacy response")
        run.phase = .failed
        run.failure = "Provider offline"
        #expect(run.agentMessages.last?.content.contains("Done") == true)
        #expect(run.agentMessages.last?.content.contains("Provider offline") == true)
        run.isAssignmentReport = true
        #expect(run.agentMessages.map(\.role) == [.assistant])
        #expect(RuntimeRequestScope.agentChat.requiresRelay(for: .agentAttachment(run: run.id, file: file.id, offset: 0, count: 3)))
    }

    @Test func rejectMismatchedFileContent() async throws {
        let file = RuntimeAgentDelivery.File(id: UUID(), name: "note.txt", size: 4, digest: "incorrect")
        do {
            _ = try await RuntimeChatFiles.download(file, run: UUID(), machine: "test") { command in
                guard case .agentAttachment(_, let id, let offset, let count) = command,
                      id == file.id, offset == 0, count == file.size else { throw RuntimeFailure("Wrong range") }
                var reply = RuntimeReply()
                reply.data = Data("test".utf8)
                return reply
            }
            Issue.record("Unverified attachment was saved")
        } catch let error as RuntimeFailure {
            #expect(error.message == "Attachment verification failed")
        }
    }

    @Test func oldHostsDoNotOptIn() {
        let submission = RuntimeSubmission(agent: UUID(), provider: .codex, prompt: "Check")
        #expect(!RuntimeRun(submission: submission).usesChatTools)
    }
}
