import Foundation
import RuntimeProtocol
import RxCodeCore
import Testing
@testable import RxCodeChatKit

@MainActor
struct RuntimeAgentSelectionTests {
    private let build = ExecutionMachine(id: "build", direct: nil, relay: nil, name: "Build")
    private let lab = ExecutionMachine(id: "lab", direct: nil, relay: nil, name: "Lab")

    private func withDirectory(_ check: (RuntimeDirectory) throws -> Void) throws {
        let suite = "RuntimeAgentSelectionTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        for machine in [build, lab] {
            try directory.recordContact(with: machine, hostName: machine.name)
        }
        try check(directory)
    }

    private func status(
        _ machine: ExecutionMachine, installed: [RuntimeProvider] = [.codex],
        permissions: Set<RuntimePermission> = [.status, .projects, .execute, .agents],
        capabilities: Set<RuntimeCapability>? = [.agents, .manageAgents, .agentProfiles, .conversations]
    ) -> RuntimeStatus {
        RuntimeStatus(name: machine.name, system: "Linux", architecture: "arm64", version: "test",
            cores: 4, memory: 0, uptime: 0, availableDisk: nil, active: 0, pending: 0, installed: installed,
            permissions: permissions, lingers: nil, capabilities: capabilities)
    }

    @Test func copiedProfilesRemainDistinctAcrossHostsAndRenames() throws {
        try withDirectory { directory in
            let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
            for host in [build, lab] {
                directory.updateStatus(status(host), on: host, route: "Direct")
                directory.updateAgents([agent], on: host)
            }
            #expect(Set(directory.contacts.map(\.id)).count == 2)
            let original = try #require(directory.contacts.first { $0.machineName == build.name })
            try directory.rename(build.id, to: "Work")
            let renamed = try #require(directory.contacts.first { $0.id == original.id })
            #expect(renamed.machineName == "Work")
            directory.updateAgents([], on: build)
            #expect(directory.contacts.map(\.machineName) == [lab.name])
        }
    }

    @Test func switchingHostsClearsHostSpecificChoices() throws {
        try withDirectory { directory in
            directory.updateStatus(status(build, installed: [.claude, .codex]), on: build, route: "Direct")
            directory.updateStatus(status(lab, installed: [.acp("gemini")]), on: lab, route: "Encrypted relay")
            let selection = AgentRuntimeSelection(directory: directory, machineID: nil)
            #expect(!selection.isRemote)
            selection.machineID = build.id
            #expect(selection.provider == .claude)
            selection.model = "custom"
            selection.memory = "Build instructions"
            selection.error = "Connection lost"
            selection.machineID = lab.id
            #expect(selection.isRemote && selection.canSave)
            #expect(selection.provider == .acp("gemini"))
            #expect(selection.model.isEmpty && selection.memory.isEmpty && selection.error == nil)
            selection.provider = .codex
            #expect(!selection.canSave)
            selection.machineID = nil
            #expect(!selection.isRemote && selection.machine == nil)
        }
    }

    @Test func creationRequiresBothFeatureSupportAndDeviceAccess() throws {
        try withDirectory { directory in
            let selection = AgentRuntimeSelection(directory: directory, machineID: build.id)
            #expect(!selection.canSave)
            for denied in [
                status(build, permissions: RuntimePermission.invited),
                status(build, permissions: [.status, .agents]),
                status(build, capabilities: [.agents, .conversations]),
                status(build, capabilities: [.manageAgents]),
                status(build, installed: []),
            ] {
                directory.updateStatus(denied, on: build, route: "Direct")
                #expect(!selection.canSave)
                #expect(selection.issue != nil)
            }
            directory.updateStatus(status(build), on: build, route: "Direct")
            #expect(selection.canSave)
        }
    }

    @Test func revokingAgentListingClearsContactsAndRejectsStaleReplies() throws {
        try withDirectory { directory in
            let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
            directory.updateStatus(status(build, permissions: RuntimePermission.invited), on: build, route: "Direct")
            directory.updateAgents([agent], on: build)
            let invited = try #require(directory.contacts.first)
            #expect(invited.canChat && !invited.canEdit)
            directory.updateStatus(status(build, capabilities: [.agents, .manageAgents]), on: build, route: "Direct")
            let editor = try #require(directory.contacts.first)
            #expect(!editor.canChat && editor.canEdit)
            directory.updateStatus(status(build, permissions: [.status]), on: build, route: "Direct")
            #expect(directory.contacts.isEmpty)
            directory.updateAgents([agent], on: build)
            #expect(directory.contacts.isEmpty)
        }
    }

    @Test func rejectedStatusInvalidatesOnlyThatHostUntilItReconnects() throws {
        try withDirectory { directory in
            let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
            for host in [build, lab] {
                directory.updateStatus(status(host), on: host, route: "Direct")
                directory.updateAgents([agent], on: host)
            }
            let selection = AgentRuntimeSelection(directory: directory, machineID: build.id)
            #expect(selection.canSave)
            let denied = RuntimeReply(error: "Device is not paired")
            #expect(throws: RuntimeFailure.self) {
                try directory.applyStatusReply(denied, on: build, route: "Direct")
            }
            #expect(!selection.canSave && selection.issue == denied.error)
            #expect(directory.routes[build.id] == nil && directory.statuses[build.id] == nil)
            directory.updateAgents([agent], on: build)
            #expect(directory.contacts.map(\.machineName) == [lab.name])
            var restored = RuntimeReply()
            restored.status = status(build)
            try directory.applyStatusReply(restored, on: build, route: "Direct")
            #expect(selection.canSave && selection.issue == nil)
        }
    }

    @Test func runningProjectsRequiresBothFeaturesAndAnInstalledClient() {
        let features: Set<RuntimeCapability> = [.projects, .conversations]
        let readOnly = status(build, capabilities: features)
        #expect(readOnly.canRunProjects && !readOnly.allows(.modifyProjects))
        #expect(!status(build, capabilities: [.projects]).canRunProjects)
        #expect(!status(build, capabilities: [.conversations]).canRunProjects)
        #expect(!status(build, installed: [], capabilities: features).canRunProjects)
        #expect(!status(build, permissions: [.projects], capabilities: features).canRunProjects)
    }

    @Test func draftOnlyTransportsSupportedProfileFields() throws {
        try withDirectory { directory in
            directory.updateStatus(status(build), on: build, route: "Direct")
            let selection = AgentRuntimeSelection(directory: directory, machineID: build.id)
            selection.model = "  model-1\n"
            selection.memory = "Use short dates."
            var profile = AgentProfile(name: "  Scout\n", symbol: "hammer.fill", colorHex: "#123456",
                petLookId: "custom", tone: .concise, personality: "Curious", instructions: "Review changes.",
                workingDirectory: "/local/private", primarySessionId: "local-session")
            profile.hookSubscriptions = ["local-hook"]
            let draft = selection.draft(profile)
            #expect(draft.name == "Scout" && draft.model == "model-1")
            #expect(draft.tone == "concise" && draft.memory == selection.memory)
            #expect(draft.personality == profile.personality && draft.symbol == profile.symbol)
            #expect(draft.colorHex == profile.colorHex)
            #expect(draft.petLookId == "custom")
            let command = directory.transportCommand(.saveAgent(draft), on: build)
            guard case .saveAgent(let sent) = command else {
                Issue.record("Expected an agent save")
                return
            }
            let data = try JSONEncoder().encode(sent)
            let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(payload.keys) == ["id", "name", "instructions", "provider", "model",
                                          "symbol", "colorHex", "tone", "personality", "memory"])

            var legacy = status(build, capabilities: nil)
            directory.updateStatus(legacy, on: build, route: "Direct")
            selection.model = " "
            #expect(selection.canSave)
            let basic = RuntimeAgent(id: profile.id, name: "Scout", instructions: profile.instructions,
                                     provider: .codex, model: nil)
            #expect(selection.draft(profile) == basic)
            legacy.agentAutomation = true
            directory.updateStatus(legacy, on: build, route: "Direct")
            #expect(selection.draft(profile).memory == selection.memory)
            legacy.capabilities = ["agents", "manageAgents"]
            directory.updateStatus(legacy, on: build, route: "Direct")
            #expect(selection.draft(profile) == basic)
        }
    }

    @Test func editingRemoteProfileKeepsHostClientLookAndMemory() throws {
        try withDirectory { directory in
            let features: Set<RuntimeCapability> = [.agents, .manageAgents, .agentProfiles, .agentAvatars, .deleteAgents]
            directory.updateStatus(status(build, installed: [.codex, .acp("gemini")], capabilities: features),
                                   on: build, route: "Direct")
            var saved = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Check releases.",
                                     provider: .acp("gemini"), model: "gemini/example")
            saved.symbol = "hammer.fill"
            saved.colorHex = "#123456"
            saved.petLookId = "cat-buddy"
            saved.personality = "Curious"
            saved.memory = "Short dates"
            saved.tone = "concise"
            directory.updateAgents([saved], on: build)
            let contact = try #require(directory.contacts.first)
            let edit = AgentRuntimeSelection(directory: directory, editing: contact)
            #expect(edit.isEditing && edit.canSave && edit.canDelete && edit.sharesAvatar)
            #expect(edit.machineID == build.id)
            #expect(edit.draft(contact.profile) == saved)
            let command = directory.transportCommand(.saveAgent(edit.draft(contact.profile)), on: build)
            guard case .saveAgent(let sent) = command else {
                Issue.record("Expected an agent save")
                return
            }
            #expect(sent == saved)
            directory.updateStatus(status(build, capabilities: features), on: build, route: "Direct")
            #expect(!edit.canSave && edit.canDelete)
            directory.updateStatus(status(build, permissions: [.projects], capabilities: features),
                                   on: build, route: "Direct")
            #expect(!edit.canDelete)
        }
    }

    @Test func legacyLookChoiceIsScopedToRuntimeAndCanBeCleared() throws {
        try withDirectory { directory in
            let saved = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
            for host in [build, lab] {
                directory.updateStatus(status(host), on: host, route: "Direct")
                directory.rememberAvatar(host.id == build.id ? "cat-buddy" : "dog-buddy", for: saved.id, on: host)
                directory.updateAgents([saved], on: host)
            }
            #expect(directory.agents[build.id]?.first?.petLookId == "cat-buddy")
            directory.rememberAvatar(nil, for: saved.id, on: build)
            directory.updateAgents([saved], on: build)
            #expect(directory.agents[build.id]?.first?.petLookId == nil)
            #expect(directory.agents[lab.id]?.first?.petLookId == "dog-buddy")
            directory.updateStatus(status(lab, capabilities: [.agents, .agentAvatars]), on: lab, route: "Direct")
            directory.updateAgents([saved], on: lab)
            #expect(directory.agents[lab.id]?.first?.petLookId == nil)
        }
    }
}
