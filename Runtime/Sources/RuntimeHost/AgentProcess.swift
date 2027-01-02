import Foundation
import RuntimeProtocol
import RxAgentClients
import RxAgentCore
import RxAgentProcess
import RuntimeTerminals
import RxCodeRuntimeCore
import Synchronization

/// The runtime owns the job and its isolation. The SDK owns the provider protocol.
final class AgentProcess {
    typealias Object = [String: Any]
    var arguments = [String]()
    var environment = [String: String]()
    var mcpServers: [Object] = []
    var authenticationMethod: String?
    /// Public messages missing from this client's session, kept out of system instructions and the journal.
    var priorMessages = ""
    var toolEvents = ToolEvents()
    /// Other people can write to this turn. It talks and uses its bridge, nothing else.
    var chatOnly = false
    /// Set for a live voice call, which has no written prompt.
    var call: CallRequest?
    private(set) var container: Container?
    /// The host validates these tools against the run's role and permissions.
    private(set) var approvedTools: Set<String> = []
    private(set) var permissionMode = PermissionMode.default
    let executable: URL
    let directory: URL
    private let submission: RuntimeSubmission
    let prompt: String
    let instructions: String
    private(set) var resume: String?
    private var job = JobLauncher()
    private var task: Task<Void, Never>?

    init(
        executable: URL, directory: URL, submission: RuntimeSubmission, instructions: String,
        resume: String?, reportPrompt: String? = nil
    ) {
        self.executable = executable
        self.directory = directory
        self.submission = submission
        self.prompt = reportPrompt ?? submission.prompt
        self.instructions = instructions
        self.resume = resume
    }

    func enter(_ container: Container) {
        self.container = container
    }

    func allow(_ bridge: ToolBridge, provider: RuntimeProvider, timeout: Int? = nil) {
        approvedTools.formUnion(bridge.tools.map { "mcp__\(bridge.name)__\($0.name)" })
        guard provider == .codex else { return }
        let server = "mcp_servers.\(bridge.name)"
        if let timeout { arguments.append("\(server).tool_timeout_sec=\(timeout)") }
        arguments.append("\(server).default_tools_approval_mode=\"approve\"")
    }

    private var projectAuto: Bool { submission.workspace != nil && permissionMode == .auto }

    private func makeClient() -> any AgentClient {
        let launcher = job.launcher(container: container)
        switch submission.provider {
        case .codex:
            // A host-managed Codex client always uses the supplied policy. Match
            // the SDK's on-request + auto_review pairing for project Auto turns.
            // The container still provides isolation in place of the CLI sandbox.
            var client = CodexClient(
                binaryPath: executable.path,
                approvalPolicy: chatOnly ? .untrusted : container == nil || projectAuto ? .onRequest : .untrusted,
                sandbox: chatOnly ? .readOnly : container == nil ? .workspaceWrite : .dangerFullAccess,
                configOverrides: arguments + (chatOnly ? ChatOnly.codexOverrides : []), environment: environment)
            client.processLauncher = launcher
            return client
        case .claude:
            var client = ClaudeCodeClient(
                binaryPath: executable.path,
                extraArguments: arguments + (chatOnly ? ChatOnly.claudeArguments + ["--strict-mcp-config"] : []),
                environment: chatOnly ? environment.merging(ChatOnly.claudeEnvironment) { $1 } : environment,
                preapprovedTools: [])
            client.usesStdioPermissions = true
            client.processLauncher = launcher
            return client
        case .opencode, .acp:
            let provider = submission.provider
            var client = ACPClient(
                binaryFile: executable, args: provider == .opencode ? ["acp"] : arguments,
                env: environment, id: provider.isAntigravity ? .antigravity : AgentClientID(provider.rawValue),
                displayName: provider.name, readTextFileCapability: false, writeTextFileCapability: false)
            client.processLauncher = launcher
            client.sessionPolicy = .singleJob(mcpServers: mcpServers.map { JSONValue(any: $0) })
            client.authenticationMethodID = authenticationMethod
            return client
        }
    }

    func start(runtime: Runtime, run: RuntimeRun, device: String?, permissionMode: PermissionMode) {
        let id = run.id
        self.permissionMode = permissionMode
        if let call {
            task = follow(call, launcher: job.launcher(container: container), runtime: runtime, id: id,
                          permissionMode: permissionMode)
            return
        }
        let client = makeClient()
        let permissions = JobPermissions(runtime: runtime, id: id, approved: approvedTools, chatOnly: chatOnly)
        var context = instructions
        if projectAuto {
            context += """

            Proceed with routine project work, including edits, builds and tests. Request approval \
            before destructive operations that would delete data or discard existing work.
            """
        }
        let request = AgentSendRequest(
            turnID: id, threadID: AgentThreadID(run.conversationID ?? id),
            resumeSessionID: resume, prompt: priorMessages + prompt, workingDirectory: directory,
            model: submission.model, permissionMode: permissionMode, contextText: context,
            permissions: permissions)
        let provider = submission.provider
        let savedSession = run.isPersonalAgentMessage ? resume : nil
        task = Task { @Sendable [job] in
            guard !Task.isCancelled else { return }
            var restoring = savedSession
            var missingSession = false
            for await event in client.send(request) {
                guard !Task.isCancelled else { break }
                if case .sessionStarted = event { restoring = nil }
                if case .failed(let error) = event, let session = restoring,
                   await AgentProcess.rejectedResume(error, session: session, provider: provider, job: job) {
                    // Let the SDK finish closing the old client before replacing it.
                    missingSession = true
                } else if case .permissionRequested(let request) = event {
                    restoring = nil
                    await permissions.delivered(request.id)
                } else {
                    await runtime.receive(event, for: id)
                }
            }
            await permissions.close()
            if Task.isCancelled { await client.cancel(turn: id) }
            await client.endSession(thread: request.threadID)
            if missingSession, restoring != nil, !Task.isCancelled,
               await runtime.recoverRejectedResume(id, device: device) { return }
            await runtime.exited(id)
        }
    }

    /// A disconnect, timeout or generic process failure doesn't prove the provider
    /// rejected the message. Only handle a refusal to open the previous thread.
    private static func rejectedResume(
        _ error: AgentError, session: String, provider: RuntimeProvider, job: JobLauncher
    ) async -> Bool {
        switch error {
        case .acpSessionRestoreFailed(let id, _):
            return id == session
        case .protocolViolation(let message), .processExited(_, let message):
            let detail = message.lowercased()
            switch provider {
            case .codex: return detail.contains("no rollout found for thread") || detail.contains("thread not found")
            case .claude:
                let rejection = "no conversation found with session id"
                if detail.contains(rejection) { return true }
                guard case .processExited = error else { return false }
                return await job.stderrContains(rejection)
            default: return false
            }
        default: return false
        }
    }

    /// The replacement keeps the accepted run and its isolation, but has no
    /// resume ID. It therefore can't take the recovery path a second time.
    func restart(runtime: Runtime, run: RuntimeRun, device: String?, mode: PermissionMode, history: String) {
        resume = nil
        priorMessages = history
        job = JobLauncher()
        container?.remove()
        container?.name += "-recovery"
        start(runtime: runtime, run: run, device: device, permissionMode: mode)
    }

    func stop() {
        task?.cancel()
        job.stop()
        container?.remove()
    }
}

/// An interrupt may arrive while a client prepares its arguments. Serialize
/// cancellation with spawn so no late process can outlive the accepted run.
private final class JobLauncher: Sendable {
    private enum State { case ready, running(ManagedProcess), stopped }
    private let state = Mutex(State.ready)

    func launcher(container: Container?) -> AgentProcessLauncher {
        AgentProcessLauncher { [self] binary, arguments, environment, directory in
            let command = Process()
            command.executableURL = URL(fileURLWithPath: binary)
            command.arguments = arguments
            command.environment = environment
            command.currentDirectoryURL = URL(fileURLWithPath: directory)
            container?.wrap(command)
            guard let executable = command.executableURL, let env = command.environment else {
                throw RuntimeFailure("Missing job launch configuration")
            }
            return try state.withLock { state in
                guard case .ready = state else { throw CancellationError() }
                let process = try ManagedProcess.launch(
                    executable: executable.path, arguments: command.arguments ?? [], environment: env,
                    workingDirectory: directory, maximumLineBytes: 4_194_304)
                state = .running(process)
                return process
            }
        }
    }

    /// Claude's exit event snapshots stderr at stdout EOF. The independent
    /// stderr reader can still be delivering the last diagnostic after exit.
    func stderrContains(_ message: String) async -> Bool {
        let process = state.withLock { state -> ManagedProcess? in
            guard case .running(let child) = state else { return nil }
            return child
        }
        guard let process else { return false }
        let deadline = ContinuousClock.now + .milliseconds(250)
        while !Task.isCancelled {
            if await process.collectedStderr().lowercased().contains(message) { return true }
            guard ContinuousClock.now < deadline else { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func stop() {
        state.withLock { state in
            if case .running(let child) = state {
                // Each SDK process leads its own group. Stop the group before
                // publishing the final workspace state, including on interrupt.
                ProcessSpawner.signal(SIGKILL, pgid: child.pid, escapees: [])
            }
            state = .stopped
        }
    }
}

/// The SDK reads stdout while it awaits approval. Wait for its matching stream
/// event so the journal includes all earlier text before exposing a decision.
private actor JobPermissions: PermissionResolving {
    let runtime: Runtime
    let id: UUID

    private var ready = Set<String>()
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    private var closed = false

    private let approved: Set<String>
    private let chatOnly: Bool

    init(runtime: Runtime, id: UUID, approved: Set<String>, chatOnly: Bool) {
        self.chatOnly = chatOnly
        self.approved = approved
        self.runtime = runtime
        self.id = id
    }

    func delivered(_ key: String) {
        if let waiter = waiting.removeValue(forKey: key) { waiter.resume() }
        else { ready.insert(key) }
    }

    func close() {
        closed = true
        for waiter in waiting.values { waiter.resume() }
        waiting.removeAll()
    }

    func resolve(_ request: PermissionRequest) async -> PermissionDecision {
        guard !closed, waiting[request.id] == nil else { return .deny }
        if ready.remove(request.id) == nil {
            await withCheckedContinuation { waiting[request.id] = $0 }
        }
        guard !closed, !Task.isCancelled, request.toolName != "AskUserQuestion" else { return .deny }
        if approved.contains(request.toolName) { return .allow }
        if chatOnly { return .deny }
        // Native Auto has already had the opportunity to decide. Honor any
        // remaining escalation, including from ACP clients without Auto.
        let detail = request.command ?? request.toolInput["file_path"]?.stringValue
            ?? request.toolInput["reason"]?.stringValue
        return await runtime.requestApproval(id, detail: [request.toolName, detail].compactMap { $0 }.joined(separator: " "))
    }
}
