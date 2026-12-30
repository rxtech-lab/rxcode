import RxCodeCore
import SwiftUI

#if os(macOS)
import AppKit

extension InputBarView {
    // MARK: - Slash / At Queries

    var slashQuery: String {
        let text = windowState.inputText
        guard !text.contains(" ") else { return "" }
        guard text.hasPrefix("/") else { return "" }
        return text
    }

    var slashFilteredCommands: [SlashCommand] {
        SlashCommandRegistry.filtered(by: slashQuery, agent: chatBridge.agentProvider)
            .filter { !isAgentConversation || $0.name != "model" }
    }

    var userMessageHistory: [String] {
        if isAgentConversation { return ComposerMessageHistory.agentMessages(in: chatBridge.messages) }
        return chatBridge.messages.filter { $0.role == .user }.map(\.content)
    }

    var fileMentionDirectory: String? {
        chatBridge.workingDirectory ?? windowState.selectedProject?.path
    }

    var fileMentionLookup: FileMentionLookup? {
        guard showAtPopup, atCategory.includes(.files), let directory = fileMentionDirectory,
              let activeAtMention else { return nil }
        return FileMentionLookup(directory: directory, query: activeAtMention.query.lowercased())
    }

    var isSearchingMentionFiles: Bool {
        guard let lookup = fileMentionLookup else { return false }
        return fileMatches?.lookup != lookup
    }

    var mcpMentionDirectory: String? {
        guard windowState.inputText.contains("@"), chatBridge.agentProvider.staticCapabilities.contains(.mcpServers),
              !chatBridge.studioKind.isStudio else { return nil }
        return chatBridge.workingDirectory ?? windowState.selectedProject?.path
    }

    var serverNames: [String] {
        guard let loadedServers, loadedServers.directory == mcpMentionDirectory else { return [] }
        return loadedServers.names
    }

    var atSections: [AtMentionSection] {
        guard let query = activeAtMention?.query else { return [] }
        func matches(_ text: String) -> Bool {
            query.isEmpty || text.localizedCaseInsensitiveContains(query)
        }

        // Keep shortcuts first in All so an existing shortcut stays the first selection.
        let categories: [AtMentionCategory] = [.shortcuts, .mcp, .files, .threads, .projects]
        return categories.filter { atCategory.includes($0) }.compactMap { category in
            let suggestions: [AtMentionSuggestion]
            switch category {
            case .all:
                return nil
            case .shortcuts:
                let matching = query.isEmpty
                    ? Array(shortcuts.prefix(20))
                    : shortcuts.filter { matches($0.name) || matches($0.message) }
                suggestions = matching.map(AtMentionSuggestion.shortcut)
            case .mcp:
                suggestions = serverNames.filter(matches).map(AtMentionSuggestion.server)
            case .files:
                guard let fileMatches, fileMatches.lookup == fileMentionLookup else { return nil }
                suggestions = fileMatches.entries.map(AtMentionSuggestion.file)
            case .threads:
                let projects = Dictionary(projectMentionCandidates.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                suggestions = matchingThreads(query).map { thread in
                    let project = projects[thread.projectId.uuidString] ?? "General"
                    return .thread(thread, detail: "\(project) · \(thread.agentProvider.displayNameText) · \(thread.id.suffix(8))")
                }
            case .projects:
                let candidates = projectMentionCandidates
                let details = ProjectMentionCandidate.displayDetails(for: candidates)
                suggestions = ProjectMentionMatcher.matchingCandidates(for: query, in: candidates).map {
                    .project($0, detail: details[$0.id] ?? nil)
                }
            }
            return suggestions.isEmpty ? nil : AtMentionSection(category: category, suggestions: suggestions)
        }
    }

    func selectSlashCommand(_ cmd: SlashCommand) {
        withAnimation(.easeOut(duration: 0.15)) { showSlashPopup = false }
        if cmd.acceptsInput && !cmd.isInteractive {
            windowState.inputText = cmd.command + " "
        } else {
            windowState.inputText = ""
            chatBridge.markUserSendRequested()
            Task { await chatBridge.sendSlashCommand(cmd.command) }
        }
    }

    func selectAtCategory(_ category: AtMentionCategory) {
        guard category != atCategory else { return }
        atCategory = category
        atSelectedID = nil
    }

    func selectedAtSuggestion(in suggestions: [AtMentionSuggestion]) -> AtMentionSuggestion? {
        suggestions.first { $0.id == atSelectedID } ?? suggestions.first
    }

    func moveAtSelection(by step: Int) -> Bool {
        guard showAtPopup else { return false }
        let suggestions = atSections.flatMap(\.suggestions)
        guard !suggestions.isEmpty else { return true }
        let index = suggestions.firstIndex { $0.id == atSelectedID } ?? 0
        atSelectedID = suggestions[(index + step + suggestions.count) % suggestions.count].id
        return true
    }

    func selectCurrentAtSuggestion() -> Bool {
        guard showAtPopup,
              let suggestion = selectedAtSuggestion(in: atSections.flatMap(\.suggestions)) else { return false }
        selectAtSuggestion(suggestion)
        return true
    }

    func selectAtSuggestion(_ suggestion: AtMentionSuggestion) {
        let text = windowState.inputText
        guard let active = currentAtMention(in: text), active == activeAtMention else { return }
        withAnimation(.easeOut(duration: 0.15)) { showAtPopup = false }

        switch suggestion {
        case .shortcut(let shortcut):
            if shortcut.isTerminalCommand {
                replaceMention(active, in: text, with: "")
                guard !chatBridge.isStreaming else { return }
                Task { await chatBridge.runTerminalCommand(shortcut.message) }
            } else {
                replaceMention(active, in: text, with: shortcut.message)
            }
        case .server(let name):
            insertMentionToken(name, in: text, active: active)
        case .file(let file):
            insertMentionToken(file.relativePath, in: text, active: active)
        case .thread(let thread, _):
            let link = ThreadDeepLink(sessionID: thread.id, projectID: thread.projectId)
            let title = thread.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            insertMentionToken("[\(title)](\(link.url.absoluteString))", in: text, active: active)
        case .project(let project, _):
            let result = ProjectMentionMatcher.applySelection(
                project, in: text, activeMention: active, existingSelections: windowState.selectedProjectMentions
            )
            windowState.selectedProjectMentions = result.selections
            applyMentionEdit(active, in: text, updated: result.text, cursor: result.cursorUTF16Offset)
        }
    }

    private func insertMentionToken(_ name: String, in text: String, active: ActiveAtMention) {
        let result = ProjectMentionMatcher.applyToken(name, in: text, activeMention: active)
        applyMentionEdit(active, in: text, updated: result.text, cursor: result.cursorUTF16Offset)
    }

    private func replaceMention(_ active: ActiveAtMention, in text: String, with replacement: String) {
        var updated = text
        updated.replaceSubrange(active.range, with: replacement)
        applyMentionEdit(active, in: text, updated: updated, cursor: active.utf16Range.location + replacement.utf16.count)
    }

    private func applyMentionEdit(_ active: ActiveAtMention, in text: String, updated: String, cursor: Int) {
        completedMentionDraft = updated
        if let editor = inputEditor.textView, editor.string == text {
            let replacementRange = NSRange(
                location: active.utf16Range.location,
                length: active.utf16Range.length + updated.utf16.count - text.utf16.count
            )
            let replacement = (updated as NSString).substring(with: replacementRange)
            editor.insertText(replacement, replacementRange: active.utf16Range)
            let selection = NSRange(location: cursor, length: 0)
            editor.setSelectedRange(selection)
            // AppKit may finish synchronizing a wrapped replacement after the Tab command.
            if cursor < updated.utf16.count {
                DispatchQueue.main.async { [weak editor] in
                    guard let editor, editor.string == updated, !editor.hasMarkedText(),
                          editor.selectedRange() == NSRange(location: updated.utf16.count, length: 0) else { return }
                    editor.setSelectedRange(selection)
                }
            }
        }
        if windowState.inputText != updated { windowState.inputText = updated }
    }

    private var projectMentionCandidates: [ProjectMentionCandidate] {
        chatBridge.projectMentionCandidatesHandler?() ?? []
    }

    private func matchingThreads(_ query: String) -> [ChatSession.Summary] {
        let projectID = windowState.selectedProject?.id
        let currentID = windowState.currentSessionId
        let threads = chatBridge.threadMentionCandidatesHandler?() ?? []
        let matches = threads.filter {
            !$0.isArchived && !$0.isSideChat && $0.id != currentID &&
                (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query))
        }
        return Array(matches.sorted { lhs, rhs in
            if (lhs.projectId == projectID) != (rhs.projectId == projectID) { return lhs.projectId == projectID }
            return lhs.updatedAt > rhs.updatedAt
        }.prefix(20))
    }

    func currentAtMention(in text: String) -> ActiveAtMention? {
        guard !chatBridge.acceptsOnlyText, text.contains("@") else { return nil }
        let editor = inputEditor.textView
        let offset: Int
        if let editor, editor.string == text {
            let selection = editor.selectedRange()
            guard !editor.hasMarkedText(), selection.length == 0 else { return nil }
            offset = selection.location
        } else {
            offset = text.utf16.count
        }
        return ProjectMentionMatcher.activeMention(
            in: text, cursorUTF16Offset: offset, candidates: projectMentionCandidates,
            selectedMentions: windowState.selectedProjectMentions,
            matchesAdditionalQuery: { !matchingThreads($0).isEmpty }
        )
    }
}
#endif
