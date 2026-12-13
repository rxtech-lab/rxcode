import RxAgentClients
import Foundation
import RxCodeCore
import os

extension CodexAppServer {
    func generateSessionTitle(firstUserMessage: String, model: String?) async -> String? {
        let trimmedUser = String(firstUserMessage.prefix(500))
        let prompt = """
        Summarize the following user message as a 3-6 word chat title. Reply with ONLY the title, no quotes, no markdown, no punctuation at the end.

        \(trimmedUser)
        """

        guard let raw = await generateCodexPlainSummary(prompt: prompt, model: model) else { return nil }
        return cleanTitle(raw)
    }

    func generateResponseNotificationSummary(responseText: String, model: String?) async -> String? {
        let trimmedResponse = String(responseText.prefix(4000))
        let prompt = """
        Summarize the following assistant response for a macOS notification. Reply with one concise sentence under 180 characters. Mention the outcome and the most important result. No markdown.

        \(trimmedResponse)
        """

        guard let raw = await generateCodexPlainSummary(prompt: prompt, model: model) else { return nil }
        return cleanNotificationSummary(raw)
    }

    func generateThreadSummary(
        previousSummary: String?,
        userMessage: String,
        finalResponse: String,
        model: String?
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
        guard let raw = await generateCodexPlainSummary(prompt: prompt, model: model) else { return nil }
        return cleanSummary(raw, limit: 1800)
    }

    func generateMemoryOperations(
        existingMemories: [(id: String, content: String)],
        userMessages: [String],
        model: String?
    ) async -> String? {
        let prompt = OpenAISummarizationService.memoryExtractionPrompt(
            existingMemories: existingMemories,
            userMessages: userMessages
        )
        guard let raw = await generateCodexPlainSummary(prompt: prompt, model: model) else { return nil }
        return cleanSummary(raw, limit: 3000)
    }

    func generateBranchBriefing(
        prompt: String,
        model: String?
    ) async -> String? {
        guard let raw = await generateCodexPlainSummary(prompt: prompt, model: model) else { return nil }
        return cleanSummary(raw, limit: 1800)
    }

    func generateCodexPlainSummary(
        prompt: String, model: String?, readOnly: Bool = false
    ) async -> String? {
        guard let binary = await findCodexBinary() else { return nil }
        let policy = CodexMCPVerificationPolicy(
            requiredBridgeName: nil, allowsComputerUsePlugin: false, disableRemoteFeatures: true,
            computerUsePluginOnly: false
        )
        let client = CodexClient(binaryPath: binary, mcpVerification: policy)
        return await SDKTextResponse.run(client, prompt: prompt, model: model, timeout: readOnly ? 30 : 90)
    }

    func cleanTitle(_ raw: String) -> String? {
        let cleaned = ChatSession.stripMarkdownEmphasis(from: raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))
        guard !cleaned.isEmpty else { return nil }

        let lower = cleaned.lowercased()
        let errorPrefixes = ["api error", "error:", "execution error", "request failed", "codex error"]
        guard !errorPrefixes.contains(where: { lower.hasPrefix($0) }) else { return nil }
        return String(cleaned.prefix(80))
    }

    func cleanNotificationSummary(_ raw: String) -> String? {
        cleanSummary(raw, limit: 180)
    }

    func cleanSummary(_ raw: String, limit: Int) -> String? {
        let errorPrefixes = ["api error", "error:", "execution error", "request failed", "codex error"]
        return GeneratedTextSanitizer.cleanSummary(raw, limit: limit, errorPrefixes: errorPrefixes)
    }
}
