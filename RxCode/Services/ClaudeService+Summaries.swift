import RxAgentClients
import Foundation
import RxCodeCore
import os

// MARK: - Title & Summary Generation

extension ClaudeCodeServer {

    /// Generate a short 3–6 word title for a chat from the first user message.
    /// Returns nil on any failure; callers should keep the placeholder title in that case.
    func generateSessionTitle(firstUserMessage: String, model: String = "claude-haiku-4-5-20251001") async -> String? {
        let trimmedUser = String(firstUserMessage.prefix(500))
        let prompt = """
        Summarize the following user message as a 3-6 word chat title. \
        Reply with ONLY the title, no quotes, no markdown, no punctuation at the end.

        \(trimmedUser)
        """
        return await generatePlainSummary(prompt: prompt, model: model, limit: 80)
    }

    func generateResponseNotificationSummary(responseText: String, model: String = "claude-haiku-4-5-20251001") async -> String? {
        let trimmedResponse = String(responseText.prefix(4000))
        let prompt = """
        Summarize the following assistant response for a macOS notification. \
        Reply with one concise sentence under 180 characters. Mention the outcome and the most important result. \
        No markdown.

        \(trimmedResponse)
        """
        return await generatePlainSummary(prompt: prompt, model: model, limit: 180)
    }

    func generateThreadSummary(
        previousSummary: String?,
        userMessage: String,
        finalResponse: String,
        model: String = "claude-haiku-4-5-20251001"
    ) async -> String? {
        let previous = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = """
        Update the stored summary for one project thread. Use the previous summary, latest user request, and final assistant response.
        Keep it factual and concise, 3-6 bullet points max. Include completed work, important decisions, files or areas touched, and unresolved follow-ups.
        Reply with only the updated summary.

        Previous summary:
        \((previous?.isEmpty == false) ? previous! : "None")

        Latest user request:
        \(String(userMessage.prefix(2000)))

        Final assistant response:
        \(String(finalResponse.prefix(4000)))
        """
        return await generatePlainSummary(prompt: prompt, model: model, limit: 1800)
    }

    func generateMemoryOperations(
        existingMemories: [(id: String, content: String)],
        userMessages: [String],
        model: String = "claude-haiku-4-5-20251001"
    ) async -> String? {
        let prompt = OpenAISummarizationService.memoryExtractionPrompt(
            existingMemories: existingMemories,
            userMessages: userMessages
        )
        return await generatePlainSummary(prompt: prompt, model: model, limit: 3000)
    }

    func generateBranchBriefing(
        prompt: String,
        model: String = "claude-haiku-4-5-20251001"
    ) async -> String? {
        return await generatePlainSummary(prompt: prompt, model: model, limit: 1800)
    }

    func generateCommitMessage(
        diff: String,
        fileSummary: String,
        model: String = "claude-haiku-4-5-20251001"
    ) async -> String? {
        let prompt = OpenAISummarizationService.commitMessagePrompt(diff: diff, fileSummary: fileSummary)
        return await generatePlainSummary(prompt: prompt, model: model, limit: 1000)
    }

    func generatePullRequestContent(
        briefing: String,
        branch: String,
        model: String = "claude-haiku-4-5-20251001"
    ) async -> String? {
        let prompt = OpenAISummarizationService.pullRequestPrompt(briefing: briefing, branch: branch)
        return await generatePlainSummary(prompt: prompt, model: model, limit: 4000)
    }

    /// Prompt for a Swift "show condition" on a custom context-menu item.
    nonisolated static func conditionScriptPrompt(requirement: String) -> String {
        """
        You are writing a Swift "show condition" for a custom context-menu item in a macOS app.
        Output ONLY a single Swift function — no prose, no markdown, no extra declarations:

            func checkShowMenu(context: Context) async throws -> Bool { ... }

        Return true to SHOW the menu item, false to HIDE it.

        The `Context` type is already defined elsewhere — do NOT redeclare it. Its API:
            struct Context {
                let projectName: String
                let projectPath: String
                let gitHubRepo: String   // "owner/repo", or empty
                let branch: String       // current branch, or empty
                let sessionId: String    // thread id, or empty
                // runs in the project directory, returns trimmed combined output:
                func shell(_ command: String) async throws -> String
                func git(_ args: String...) async throws -> String
            }

        Foundation is available. Keep the check read-only (no mutations). Use `try await`
        for context.shell/context.git. Return only the function.

        Requirement: \(requirement)
        """
    }

    /// Pull the Swift source out of a model reply, stripping a single ```/```swift
    /// fenced block if present. Returns nil for empty output.
    static func extractGeneratedSwift(from raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if let fenceStart = text.range(of: "```") {
            var rest = String(text[fenceStart.upperBound...])
            // Drop an optional language tag (e.g. "swift") on the opening fence line.
            if let newline = rest.firstIndex(of: "\n") {
                let firstLine = rest[..<newline].trimmingCharacters(in: .whitespaces)
                if firstLine.isEmpty || firstLine.lowercased() == "swift" {
                    rest = String(rest[rest.index(after: newline)...])
                }
            }
            if let fenceEnd = rest.range(of: "```") {
                rest = String(rest[..<fenceEnd.lowerBound])
            }
            text = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }

    /// Runs a one-shot prompt and returns the reply verbatim — no summary
    /// sanitizer — so generated code keeps its formatting.
    func generateRawResponse(prompt: String, model: String, textOnly: Bool = false) async -> String? {
        guard let binary = await findClaudeBinary() else { return nil }
        return await SDKTextResponse.run(
            ClaudeCodeClient(binaryPath: binary), prompt: prompt, model: model, timeout: textOnly ? 30 : 90
        )
    }

    func generatePlainSummary(prompt: String, model: String, limit: Int) async -> String? {
        guard let raw = await generateRawResponse(prompt: prompt, model: model) else { return nil }
        return cleanGeneratedSummary(raw, limit: limit)
    }

    func cleanGeneratedSummary(_ raw: String, limit: Int) -> String? {
        let errorPrefixes = ["api error", "error:", "execution error", "request failed", "claude error"]
        return GeneratedTextSanitizer.cleanSummary(raw, limit: limit, errorPrefixes: errorPrefixes)
    }

}
