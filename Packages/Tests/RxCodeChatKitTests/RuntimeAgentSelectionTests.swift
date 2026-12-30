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
        try withDirectory { directory, _ in try check(directory) }
    }

    private func withDirectory(_ check: (RuntimeDirectory, UserDefaults) throws -> Void) throws {
        let suite = "RuntimeAgentSelectionTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        for machine in [build, lab] {
            try directory.recordContact(with: machine, hostName: machine.name)
        }
        try check(directory, defaults)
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

    @Test func promptDeletionsSurviveRelaunchOnlyForThePairedHost() throws {
        try withDirectory { directory, defaults in
            directory.updateStatus(status(build), on: build, route: "Direct")
            let id = UUID()
            try directory.deletePrompt(id, on: build.id)
            let restored = RuntimeDirectory(defaults: defaults)
            #expect(restored.deletedPrompts[build.id] == [id])
            #expect(restored.deletedPrompts[lab.id] == nil)
            restored.updateStatus(status(build, permissions: [.status]), on: build, route: "Direct")
            #expect(RuntimeDirectory(defaults: defaults).deletedPrompts[build.id] == nil)
        }
    }

    @Test func relaunchShowsOfflineContactsUntilProfilesArrive() throws {
        try withDirectory { directory, defaults in
            let host = status(build, installed: [.acp("gemini")])
            directory.updateStatus(host, on: build, route: "Direct")
            var scout = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Private instructions",
                                     provider: .acp("gemini"), model: "gemini/example")
            scout.memory = "Private memory"
            scout.personality = "Private personality"
            scout.tone = "concise"
            scout.symbol = "hammer.fill"
            scout.colorHex = "#123456"
            directory.rememberAvatar("cat-buddy", for: scout.id, on: build)
            directory.updateAgents([scout], on: build)
            let original = try #require(directory.contacts.first)

            let reopened = RuntimeDirectory(defaults: defaults)
            let cached = try #require(reopened.contacts.first)
            #expect(cached.id == original.id && cached.name == scout.name)
            #expect(cached.agent.provider == scout.provider && cached.agent.model == scout.model)
            #expect(cached.colorHex == scout.colorHex && cached.agent.symbol == scout.symbol)
            #expect(cached.agent.petLookId == "cat-buddy" && cached.agent.tone == scout.tone)
            #expect(cached.agent.instructions.isEmpty && cached.agent.memory == nil && cached.agent.personality == nil)
            #expect(!cached.isConnected && !cached.canChat && !cached.canEdit)
            #expect(reopened.routes.isEmpty && reopened.statuses.isEmpty && reopened.agents.isEmpty)

            reopened.updateStatus(host, on: build, route: "Direct")
            let pending = try #require(reopened.contacts.first)
            #expect(!pending.isConnected && !pending.canChat && !pending.canEdit)
            let renamed = RuntimeAgent(id: scout.id, name: "Reviewer", instructions: "Review changes",
                                       provider: .claude, model: nil)
            reopened.updateAgents([renamed], on: build)
            let live = try #require(reopened.contacts.first)
            #expect(live.id == cached.id && live.name == renamed.name && live.agent.instructions == renamed.instructions)
            #expect(live.isConnected && live.canChat && live.canEdit)
            #expect(RuntimeDirectory(defaults: defaults).contacts.map(\.name) == [renamed.name])
        }
    }

    @Test func singleAgentChangesBeforeSyncPreserveUnrelatedCachedContacts() throws {
        try withDirectory { directory, defaults in
            let scout = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
            let planner = RuntimeAgent(id: UUID(), name: "Planner", instructions: "", provider: .claude, model: nil)
            directory.updateStatus(status(build), on: build, route: "Direct")
            directory.updateAgents([scout, planner], on: build)
            let reopened = RuntimeDirectory(defaults: defaults)
            reopened.updateStatus(status(build), on: build, route: "Direct")
            reopened.updateAgents([scout], on: build, changedID: scout.id)
            #expect(reopened.contacts.map(\.name) == ["Planner", "Scout"])
            #expect(reopened.contacts.map(\.canEdit) == [false, true])
            #expect(RuntimeDirectory(defaults: defaults).contacts.map(\.name) == ["Planner", "Scout"])
            reopened.updateAgents([], on: build, changedID: scout.id)
            #expect(RuntimeDirectory(defaults: defaults).contacts.map(\.name) == ["Planner"])
            reopened.updateAgents([], on: build)
            #expect(reopened.contacts.isEmpty)
            #expect(RuntimeDirectory(defaults: defaults).contacts.isEmpty)
        }
    }

    @Test func copiedProfilesRemainDistinctAcrossHostsAndRenames() throws {
        try withDirectory { directory, defaults in
            let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
            for host in [build, lab] {
                directory.updateStatus(status(host), on: host, route: "Direct")
                directory.updateAgents([agent], on: host)
            }
            #expect(Set(directory.contacts.map(\.id)).count == 2)
            #expect(Set(directory.contacts.map(\.appOwner)).count == 2)
            #expect(Set(directory.contacts.map(\.mailboxID)).count == 2)
            let original = try #require(directory.contacts.first { $0.machineName == build.name })
            #expect(original.appOwner == "runtime:\(build.id):\(agent.id.uuidString)")
            #expect(original.mailboxID != agent.id)
            try directory.rename(build.id, to: "Work")
            let renamed = try #require(directory.contacts.first { $0.id == original.id })
            #expect(renamed.machineName == "Work")
            #expect(renamed.appOwner == original.appOwner)
            #expect(renamed.mailboxID == original.mailboxID)
            let editing = AgentRuntimeSelection(directory: directory, editing: renamed)
            #expect(editing.mailboxID(for: agent.id) == original.mailboxID)
            #expect(AgentRuntimeSelection(directory: directory).mailboxID(for: agent.id) == agent.id)
            #expect(RuntimeDirectory(defaults: defaults).contacts.map(\.machineName) == [lab.name, "Work"])
            directory.updateAgents([], on: build)
            #expect(directory.contacts.map(\.machineName) == [lab.name])
            #expect(RuntimeDirectory(defaults: defaults).contacts.map(\.machineName) == [lab.name])
        }
    }

    @Test func appCatalogRequiresLiveConversationAndSupportedHost() async {
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
        let permissions = RuntimePermission.invited
        let supported: Set<RuntimeCapability> = [.agents, .conversations, .agentApps]
        let host = status(build, permissions: permissions, capabilities: supported)
        #expect(host.allows(.agentApps))
        let denied = status(build, permissions: [.status, .projects], capabilities: supported)
        #expect(!denied.allows(.agentApps))
        let legacy = status(build, capabilities: nil)
        #expect(!legacy.supports(.agentApps))
        for (connection, connected) in [(host, false), (legacy, true), (denied, true)] {
            let contact = RemoteAgentContact(machine: build, agent: agent, status: connection, isConnected: connected)
            await #expect(throws: RuntimeFailure.self) { try await contact.publishedApps() }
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
        try withDirectory { directory, defaults in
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
            #expect(RuntimeDirectory(defaults: defaults).contacts.isEmpty)
        }
    }

    @Test func rejectedStatusInvalidatesOnlyThatHostUntilItReconnects() throws {
        try withDirectory { directory, defaults in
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
            #expect(RuntimeDirectory(defaults: defaults).contacts.map(\.machineName) == [lab.name])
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

    @Test func personalPagesRequireTheirHostFeatureAndDevicePermissions() {
        let features = Set(RuntimeCapability.allCases)
        let admin = status(build, capabilities: features)
        let guest = status(build, permissions: RuntimePermission.invited, capabilities: features)
        let legacy = status(build, capabilities: [.agents, .manageAgents, .agentProfiles, .agentAutomation])
        for page in [AgentPage.subagents, .memory, .schedules, .hooks] {
            #expect(page.isAvailable(on: admin))
            #expect(!page.isAvailable(on: guest))
            #expect(!page.isAvailable(on: nil))
        }
        #expect(AgentPage.history.isAvailable(on: guest))
        #expect(AgentPage.memory.isAvailable(on: legacy))
        #expect(AgentPage.schedules.isAvailable(on: legacy))
        #expect(!AgentPage.subagents.isAvailable(on: legacy))
    }

    @Test func assignmentsStayOutOfTheHelpersPersonalChat() {
        let owner = UUID()
        let helper = RuntimeAgent(id: UUID(), name: "Reviewer", instructions: "", provider: .claude, model: nil)
        let personal = RuntimeRun(submission: .init(agent: helper.id, provider: .claude, prompt: "Hello"))
        let assignment = RuntimeRun(submission: .init(agent: helper.id, provider: .claude,
                                                     prompt: "Review", delegatedBy: owner))
        let followUp = RuntimeRun(submission: .init(agent: helper.id, parent: assignment.id, provider: .claude,
                                                   prompt: "Continue", delegatedBy: owner))
        let other = RuntimeRun(submission: .init(agent: helper.id, provider: .claude,
                                                prompt: "Build", delegatedBy: UUID()))
        let runs = [personal, assignment, followUp, other]
        let summaries = RuntimeConversation.group(runs)
        let delegated = AgentPage.subagents.conversations(for: owner, in: summaries)
        #expect(delegated.map(\.id) == [assignment.id])
        #expect(delegated.first?.title == "Review")
        #expect(delegated.first?.latest.id == followUp.id)
        #expect(AgentPage.history.conversations(for: helper.id, in: summaries).map(\.id) == [personal.id])
        #expect(MachineAgents.latest(helper, runs: runs)?.id == personal.id)
    }

    @Test func memoryEditsIncludeTheOriginalValueAndPreserveLegacyFields() async throws {
        let suite = "RuntimeAgentMemory.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        let agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review", provider: .codex, model: nil)
        var updated = agent
        updated.memory = "Check both builds."
        directory.updateStatus(status(build, capabilities: [.agents, .agentMemory]), on: build, route: "Direct")
        let profileEdit = RuntimeCommand.saveAgentProfile(updated, expectedMemory: "Previous")
        guard case .saveAgentProfile(let draft, let expected) = directory.transportCommand(profileEdit, on: build) else {
            throw RuntimeFailure("Expected a conditional profile edit")
        }
        #expect(draft == updated && expected == "Previous")
        let saved = try await directory.saveMemory(updated.memory, for: agent, on: build) { command in
            guard case .saveAgentMemory(let id, let value, let expected) = command else {
                throw RuntimeFailure("Expected a memory-only edit")
            }
            #expect(id == agent.id && expected == nil && value == updated.memory)
            var reply = RuntimeReply()
            reply.agents = [updated]
            return reply
        }
        #expect(saved == updated)
        directory.updateStatus(status(build), on: build, route: "Direct")
        guard case .saveAgent(let legacyDraft) = directory.transportCommand(profileEdit, on: build) else {
            throw RuntimeFailure("Expected a legacy profile edit")
        }
        #expect(legacyDraft == updated)
        directory.rememberAvatar("cat-buddy", for: agent.id, on: build)
        directory.updateAgents([updated], on: build)
        var latest = updated
        latest.tone = "concise"
        var written: RuntimeAgent?
        let legacy: RuntimeAgentRequest = { command in
            var reply = RuntimeReply()
            switch command {
            case .agents: reply.agents = [latest]
            case .saveAgent(let profile): written = profile
            default: throw RuntimeFailure("Unexpected command")
            }
            return reply
        }
        do {
            _ = try await directory.saveMemory("Outdated", for: agent, on: build, request: legacy)
            Issue.record("Stale drafts must not replace a newer memory")
        } catch is RuntimeFailure {}
        #expect(written == nil)
        let cleared = try await directory.saveMemory(nil, for: updated, on: build, request: legacy)
        #expect(written == cleared && cleared.memory == nil)
        #expect(cleared.tone == latest.tone && cleared.petLookId == "cat-buddy")
    }

    @Test func remoteMemoryUsesTheSharedRequestsAndFallsBackOnOlderRuntimes() async throws {
        let suite = "RuntimeAgentMemorySource.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = RuntimeDirectory(defaults: defaults)
        var agent = RuntimeAgent(id: UUID(), name: "Scout", instructions: "Review", provider: .codex, model: nil)
        agent.memory = "Check both builds."

        directory.updateStatus(status(build, capabilities: [.agents, .agentMemoryDatabase]), on: build, route: "Direct")
        let catalog = AgentMemoryCatalog(activeStore: "SQLite", collections: [.init(name: "builds", count: 2)])
        let current = AgentMemorySource(machine: build, agent: agent, directory: directory) { command in
            guard case .agentMemory(agent.id, .collections) = command else { throw RuntimeFailure("Unexpected command") }
            var reply = RuntimeReply()
            reply.memory = .init(catalog: catalog)
            return reply
        }
        #expect(current.hasDatabase && current.isConnected())
        #expect(try await current.perform(.collections, agent.id).catalog?.collections.first?.name == "builds")

        directory.updateStatus(status(build), on: build, route: "Direct")
        let older = AgentMemorySource(machine: build, agent: agent, directory: directory) { command in
            switch command {
            case .agents: break
            case .saveAgent(let profile): agent = profile
            default: throw RuntimeFailure("Unexpected command")
            }
            var reply = RuntimeReply()
            reply.agents = [agent]
            return reply
        }
        #expect(!older.hasDatabase)
        let note = try #require(try await older.perform(.notes, agent.id).notes?.first)
        #expect(note.id == agent.id && note.content == "Check both builds.")
        let added = try await older.perform(.addNote(content: "Use short dates.", kind: .note), agent.id)
        #expect(added.notes?.count == 1)
        #expect(agent.memory == "Check both builds.\n\nUse short dates.")
        #expect(try await older.perform(.deleteNote(note.id), agent.id).notes?.isEmpty == true)
        #expect(agent.memory == nil)
        await #expect(throws: RuntimeFailure.self) { try await older.perform(.graph, agent.id) }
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

    @Test func modelShortcutOnlyChangesModelAndClientOnLatestProfile() throws {
        try withDirectory { directory in
            directory.updateStatus(status(build, installed: [.codex, .claude], capabilities: Set(RuntimeCapability.allCases)),
                                   on: build, route: "Direct")
            let old = RuntimeAgent(id: UUID(), name: "Scout", instructions: "", provider: .codex, model: nil)
            directory.updateAgents([old], on: build)
            let contact = try #require(directory.contacts.first)
            let edit = AgentRuntimeSelection(directory: directory, editing: contact)
            edit.provider = .claude
            edit.model = " sonnet "
            var updated = RuntimeAgent(id: old.id, name: "Reviewer", instructions: "Read the notes.",
                                       provider: .codex, model: nil)
            updated.petLookId = "new-look"
            updated.avatarRevision = UUID()
            updated.memory = "A change from another device"
            directory.updateAgents([updated], on: build)
            updated.provider = .claude
            updated.model = "sonnet"
            updated.avatarBaseline = .init(look: updated.petLookId, revision: updated.avatarRevision)
            #expect(try edit.modelDraft() == updated)
            directory.updateAgents([], on: build)
            #expect(throws: RuntimeFailure.self) { try edit.modelDraft() }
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
