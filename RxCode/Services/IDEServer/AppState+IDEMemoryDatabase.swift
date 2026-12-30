import Foundation
import RxCodeCore

extension AppState {
    var agentMemoryDatabase: MemoryDatabaseRouter {
        if let router = memoryDatabaseRouterInstance { return router }
        let workspace = activeWorkspace
        let cloudURL = Bundle.main.object(forInfoDictionaryKey: "AutopilotBaseURL") as? String
        let flowcy = FlowcyMemoryDatabase(baseURL: cloudURL.flatMap(URL.init(string:)) ?? URL(string: "https://www.flowcy.dev")!,
            token: { [weak self] refresh in
                guard let self, activeWorkspace.id == workspace.id else { return nil }
                return await rxAuth.accessToken(forceRefresh: refresh)
            }, project: { [weak self] id in
                guard let self, activeWorkspace.id == workspace.id else { return nil }
                if let project = sessionProject(id: id)?.cloudId { return project }
                return try? await agentMemoryDatabase.mappedProject(id)
            })
        let router = MemoryDatabaseRouter(directory: workspace.storageURL.appendingPathComponent("AgentMemoryDatabase", isDirectory: true), flowcy: flowcy)
        memoryDatabaseRouterInstance = router
        return router
    }

    private func structuredMemoryScope(sessionKey: String) throws -> MemoryDatabaseScope {
        guard let context = agentContext(forSession: sessionKey) else {
            throw MemoryDatabaseError(.unavailable, "The memory database is available only to agents in the Agents tab.")
        }
        return .profile(context.agent.id)
    }

    /// NoSQL and graph memory tools, offered only to agents from the Agents tab.
    func agentMemoryDatabaseTools(forSession sessionKey: String) -> [IDETool] {
        agentContext(forSession: sessionKey) == nil ? [] : IDEToolRegistry.memoryDatabaseTools
    }

    func handleMemoryDatabaseTool(_ name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        do {
            let scope = try structuredMemoryScope(sessionKey: sessionKey)
            let state = sessionStates[resolveCurrentSessionId(sessionKey)] ?? sessionStates[sessionKey]
            if IDEToolRegistry.memoryDatabaseWriteTools.contains(name), state?.planMode == true || state?.permissionMode == .plan {
                throw MemoryValidation.invalid("The agent memory database is read-only in Plan mode.")
            }
            return textResult(try await AgentMemoryTools.call(name, arguments: arguments, scope: scope,
                documents: agentMemoryDatabase, graph: .shared, directory: activeWorkspace.storageURL))
        } catch let error as MemoryDatabaseError {
            var object = textResult(AgentMemoryTools.failure(error)).objectValue ?? [:]
            object["isError"] = true
            return .object(object)
        }
    }
}
