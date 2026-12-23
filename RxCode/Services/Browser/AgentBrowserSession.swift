import AppKit
import RxCodeCore
import RxCodeSync
import WebKit

/// CDP sends from a different actor. Serialize revocation with the actual socket
/// enqueue, including the interval after a connection or isolated world is ready.
nonisolated final class BrowserDispatchPermit: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false

    func revoke() { lock.withLock { revoked = true } }

    func dispatch(_ send: () -> Void) throws {
        try lock.withLock {
            guard !revoked else { throw IDEToolError.handlerFailed("Browser access ended before dispatch. The action was canceled.") }
            send()
        }
    }
}

@MainActor @Observable
final class AgentBrowserSessions {
    private var sessions: [String: AgentBrowserSession] = [:]

    subscript(thread: String) -> AgentBrowserSession? { sessions[thread] }

    func open(for thread: String, engine: BrowserEngineKind? = nil) -> AgentBrowserSession {
        if let session = sessions[thread] { return session }
        let owner = WorkspaceBrowser(engineOverride: engine)
        let tab = owner.makeAgentTab()
        return install(tab, owner: owner, thread: thread, shared: false)
    }

    @discardableResult
    func share(_ tab: WorkspaceBrowserTab, with thread: String) -> AgentBrowserSession? {
        guard let browser = tab.browser, !tab.isClosed, browser.activeEngine == tab.engine,
              browser.tabs.contains(where: { $0 === tab }), tab.agentSession == nil else { return nil }
        end(thread)
        return install(tab, owner: browser, thread: thread, shared: true)
    }

    private func install(_ tab: WorkspaceBrowserTab, owner: WorkspaceBrowser, thread: String, shared: Bool) -> AgentBrowserSession {
        let session = AgentBrowserSession(tab: tab, owner: owner, shared: shared)
        sessions[thread] = session
        tab.agentSession = session
        session.onEnd = { [weak self, weak session] in
            guard let self, let key = self.sessions.first(where: { $0.value === session })?.key else { return }
            self.sessions[key] = nil
        }
        return session
    }

    func redirect(from old: String, to new: String) {
        guard old != new, let session = sessions.removeValue(forKey: old) else { return }
        end(new)
        sessions[new] = session
    }

    func end(_ thread: String) { sessions[thread]?.end() }
}

@MainActor
final class AgentBrowserSession: Identifiable {
    let id = UUID()
    let tab: WorkspaceBrowserTab
    let owner: WorkspaceBrowser
    let shared: Bool
    let permit = BrowserDispatchPermit()
    var onEnd: (() -> Void)?
    private var busy = false
    private var waiting: [CheckedContinuation<Bool, Never>] = []
    private(set) var ended = false
    private(set) var revision: UInt64 = 0
    var feed = AgentBrowserFeed()

    init(tab: WorkspaceBrowserTab, owner: WorkspaceBrowser, shared: Bool) {
        self.tab = tab
        self.owner = owner
        self.shared = shared
        BrowserEngineManager.shared.browserSessions.add(self)
        if tab.engine == .webkit && tab.webView.bounds.isEmpty {
            tab.webView.frame.size = CGSize(width: 1024, height: 768)
        }
    }

    func didNavigate() {
        revision += 1
        feed.invalidatePage()
    }

    func end() {
        guard !ended else { return }
        ended = true
        permit.revoke()
        for waiter in waiting { waiter.resume(returning: false) }
        waiting.removeAll()
        feed.stop(tab)
        tab.agentSession = nil
        onEnd?()
        if !shared { tab.close() }
    }

    func validate() throws {
        try Task.checkCancellation()
        guard !ended, tab.agentSession === self, !tab.isClosed, tab.engine == owner.activeEngine,
              owner.tabs.contains(where: { $0 === tab }) else {
            throw IDEToolError.handlerFailed("Browser access ended. Ask the user to share the tab again.")
        }
    }

    /// One page operation at a time per grant. A subsequent grant, even for the
    /// same UUID, never drains an old grant's queue.
    func perform(_ action: () async throws -> JSONValue) async throws -> JSONValue {
        try validate()
        if busy {
            let ready = await withCheckedContinuation { waiting.append($0) }
            guard ready else { throw IDEToolError.handlerFailed("Canceled before dispatch because browser access ended.") }
        }
        busy = true
        defer {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume(returning: true) }
        }
        try validate()
        return try await action()
    }

    func waitForPage() async throws {
        for _ in 0..<160 where tab.isLoading {
            try validate()
            try await Task.sleep(for: .milliseconds(50))
        }
        try validate()
        if let failure = tab.failure { throw IDEToolError.handlerFailed(failure) }
        guard !tab.isLoading else { throw IDEToolError.handlerFailed("The page is still loading. Inspect it again shortly.") }
    }

    func navigate(_ action: String, url: URL?) async throws {
        try validate()
        if let chrome = tab.chromeController {
            try await chrome.navigateForAgent(action, url: url, permit: permit)
            return
        }
        switch action {
        case "back" where tab.canGoBack: tab.goBack()
        case "forward" where tab.canGoForward: tab.goForward()
        case "reload": tab.reload()
        case "open":
            guard let url else { throw IDEToolError.invalidArguments("Provide a web address.") }
            tab.load(url)
        default: throw IDEToolError.invalidArguments("This navigation action is unavailable.")
        }
    }
}
