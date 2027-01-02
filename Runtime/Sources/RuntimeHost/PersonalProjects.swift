import Foundation
import RuntimeProtocol

extension Runtime {
    /// The owner's own chat reaches every project folder once commands or files are on. A group never does.
    private func chatProjects(_ whatsApp: WhatsAppRun) -> (instructions: String, mounts: [Container.Mount]) {
        guard let chat = whatsApp.chat, !chat.group, !chat.computerTools.isEmpty else { return ("", []) }
        let paths = Set(state.folders.values).sorted().compactMap {
            try? Workspace.folder($0, under: workspaces, create: false).path
        }
        guard !paths.isEmpty else { return ("", []) }
        return ("\n\nProject folders of your owner:\n" + paths.joined(separator: "\n") + "\n", paths.map { .init($0, writable: true) })
    }

    /// A personal chat keeps its own working directory. Only project names in a
    /// user prompt select working copies. Never scan model output or tool results.
    func personalProjects(for run: RuntimeRun) -> (instructions: String, mounts: [Container.Mount]) {
        if let whatsApp = whatsAppRun(run.submission) { return chatProjects(whatsApp) }
        guard run.isAssignmentReport != true, run.isPersonalAgentMessage, !run.isVoiceCall, run.submission.taskID == nil else { return ("", []) }
        let folders = Set(state.folders.values).sorted().compactMap {
            try? Workspace.folder($0, under: workspaces, create: false)
        }
        guard !folders.isEmpty else { return ("", []) }
        func mentioned(in text: String) -> [URL] {
            let words = Set(text.lowercased().split { character in
                !character.isASCII || !(character.isLetter || character.isNumber || "-_.".contains(character))
            }.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
            return folders.filter { folder in
                let name = folder.lastPathComponent
                return name.allSatisfy(\.isASCII) ? words.contains(name.lowercased()) : text.contains(name)
            }
        }
        var selected = mentioned(in: run.submission.prompt)
        // A follow-up such as "check the tests too" keeps the last explicit selection.
        var parent = run.submission.parent
        while selected.isEmpty, let id = parent, let previous = runs[id], previous.isPersonalAgentMessage,
              previous.conversationID == run.conversationID, previous.submission.agent == run.submission.agent {
            if previous.isAssignmentReport != true { selected = mentioned(in: previous.submission.prompt) }
            parent = previous.submission.parent
        }
        let names = folders.map(\.lastPathComponent).joined(separator: ", ")
        let paths = selected.map(\.path).joined(separator: "\n")
        let guidance = """

        RxCode projects registered on this runtime (folder names): \(names)
        Ask the user to name a project to inspect it. For edits use a project thread.
        """
        guard !selected.isEmpty else { return (guidance + "\n", []) }
        return (guidance + "\nInspect these local working copies read-only before searching online:\n" + paths + "\n",
                selected.map { Container.Mount($0.path) })
    }
}
