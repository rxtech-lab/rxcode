import AuthenticationServices
import Combine
import RxCodeCore
import Security
import SwiftUI
import WebKit

@MainActor @Observable
final class WorkspaceBrowser {
    private struct SavedSession: Codable, Equatable {
        let addresses: [URL?]
        let selectedIndex: Int?
    }

    @ObservationIgnored private let sessionKey: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let previousSessionKeys: [String]
    @ObservationIgnored private let engineOverride: BrowserEngineKind?
    @ObservationIgnored private var hasRestoredSession = false
    @ObservationIgnored private var isRestoringSession = false
    @ObservationIgnored private var lastSavedSession: SavedSession?

    var browserLink: FlowcySetupLink?
    var threadLink: ThreadDeepLink?
    private(set) var tabs: [WorkspaceBrowserTab] = []
    var selectedID: UUID? {
        didSet {
            guard selectedID != oldValue else { return }
            if let tab = selectedTab {
                let previous = tabs.first { $0.id == oldValue }
                if tab.engine == .webkit {
                    BrowserExtensionManager.shared.didActivate(tab, previous: previous?.engine == .webkit ? previous : nil)
                    didFocus()
                }
            }
            saveSession()
        }
    }
    var selectedTab: WorkspaceBrowserTab? { tabs.first { $0.id == selectedID } }
    /// How browser extensions see this browser: one window holding its tabs.
    @ObservationIgnored private(set) var extensionWindow: BrowserExtensionWindow!

    var activeEngine: BrowserEngineKind {
        engineOverride ?? BrowserEngineManager.shared.activeEngine
    }

    init(
        sessionKey: String? = nil,
        defaults: UserDefaults = .standard,
        previousSessionKeys: [String] = [],
        engineOverride: BrowserEngineKind? = nil
    ) {
        self.sessionKey = sessionKey
        self.defaults = defaults
        self.previousSessionKeys = previousSessionKeys
        self.engineOverride = engineOverride
        extensionWindow = BrowserExtensionWindow(browser: self)
    }

    func restoreSessionIfNeeded() {
        guard let sessionKey, !hasRestoredSession else { return }
        hasRestoredSession = true
        func load(_ key: String) -> SavedSession? {
            guard let data = defaults.data(forKey: key) else { return nil }
            return try? JSONDecoder().decode(SavedSession.self, from: data)
        }
        let saved = load(sessionKey)
        let previous = saved == nil ? previousSessionKeys.compactMap(load).filter { !$0.addresses.isEmpty } : []
        guard let session = saved ?? previous.first.map({ first in
            SavedSession(addresses: previous.flatMap(\.addresses), selectedIndex: first.selectedIndex)
        }) else { return }

        isRestoringSession = true
        defer {
            isRestoringSession = false
            if saved == nil { saveSession() }
        }
        lastSavedSession = saved
        let restoredTabs = session.addresses.map { address in
            let tab = appendTab()
            if let address, Self.isWebURL(address) { tab.load(address) }
            return tab
        }
        if let index = session.selectedIndex, restoredTabs.indices.contains(index) {
            selectedID = restoredTabs[index].id
        } else {
            selectedID = restoredTabs.first?.id
        }
    }

    /// Rebuilds open tabs when the user switches the browser engine in Settings,
    /// preserving each tab's current address and the active tab index.
    func syncEngineIfNeeded() {
        let targetEngine = activeEngine
        guard !tabs.isEmpty, tabs.contains(where: { $0.engine != targetEngine }) else { return }

        let savedAddresses = tabs.map { $0.address ?? $0.restorableAddress }
        let selectedIndex = tabs.firstIndex { $0.id == selectedID } ?? 0

        isRestoringSession = true
        defer {
            isRestoringSession = false
            saveSession()
        }

        let oldTabs = tabs
        tabs.removeAll()
        for old in oldTabs {
            if old.engine == .webkit {
                BrowserExtensionManager.shared.didClose(old)
            }
            old.close()
        }

        let rebuilt = savedAddresses.map { address in
            let tab = appendTab(engine: targetEngine)
            if let address, Self.isWebURL(address) {
                tab.load(address)
            }
            return tab
        }

        if rebuilt.indices.contains(selectedIndex) {
            selectedID = rebuilt[selectedIndex].id
        } else {
            selectedID = rebuilt.first?.id
        }
    }

    fileprivate func saveSession() {
        guard let sessionKey, !isRestoringSession else { return }
        let session = SavedSession(addresses: tabs.map(\.restorableAddress),
                                   selectedIndex: tabs.firstIndex { $0.id == selectedID })
        guard session != lastSavedSession, let data = try? JSONEncoder().encode(session) else { return }
        defaults.set(data, forKey: sessionKey)
        lastSavedSession = session
    }

    @discardableResult
    func addTab(url: URL? = nil, configuration: WKWebViewConfiguration? = nil, activate: Bool = true) -> WorkspaceBrowserTab {
        restoreSessionIfNeeded()
        let engine: BrowserEngineKind = configuration != nil ? .webkit : activeEngine
        let tab = appendTab(configuration: configuration, engine: engine)
        if let url { tab.load(url) }
        if activate || selectedID == nil { selectedID = tab.id }
        saveSession()
        return tab
    }

    /// A separate, unsaved browser owns the thread's tab. It never activates
    /// the user's extension window, tab strip or first responder.
    func makeAgentTab() -> WorkspaceBrowserTab {
        let tab: WorkspaceBrowserTab
        if activeEngine == .chrome {
            tab = WorkspaceBrowserTab(chromeIn: self)
        } else {
            let config = WKWebViewConfiguration()
            config.preferences.inactiveSchedulingPolicy = .none
            tab = WorkspaceBrowserTab(configuration: config, browser: self)
        }
        tabs.append(tab)
        return tab
    }

    private func appendTab(
        configuration: WKWebViewConfiguration? = nil,
        engine: BrowserEngineKind? = nil
    ) -> WorkspaceBrowserTab {
        let resolvedEngine = engine ?? (configuration != nil ? .webkit : activeEngine)
        let tab: WorkspaceBrowserTab
        if resolvedEngine == .chrome {
            tab = WorkspaceBrowserTab(chromeIn: self)
            tabs.append(tab)
        } else {
            let extensions = BrowserExtensionManager.shared
            tab = WorkspaceBrowserTab(
                configuration: extensions.webViewConfiguration(configuration ?? WKWebViewConfiguration()),
                browser: self
            )
            tabs.append(tab)
            if tabs.filter({ $0.engine == .webkit }).count == 1 { extensions.didOpen(extensionWindow) }
            extensions.didOpen(tab)
        }
        return tab
    }

    /// Tells extensions this browser is the one the user is working in.
    func didFocus() {
        guard tabs.contains(where: { $0.engine == .webkit }) else { return }
        BrowserExtensionManager.shared.focus(extensionWindow)
    }

    func open(_ url: URL) {
        restoreSessionIfNeeded()
        if let selectedTab, selectedTab.address == nil {
            selectedTab.load(url)
        } else {
            addTab(url: url)
        }
    }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        if tab.engine == .webkit {
            BrowserExtensionManager.shared.didClose(tab)
        }
        tab.close()
        if tabs.isEmpty {
            addTab()
        } else if selectedID == id {
            selectedID = tabs[min(index, tabs.count - 1)].id
        }
        saveSession()
    }

    /// Moves a tab into another tab's slot, or to the end when `target` is nil.
    func move(_ id: UUID, to target: UUID?) {
        guard let from = tabs.moveTab(id, to: target), let tab = tabs.first(where: { $0.id == id }) else { return }
        if tab.engine == .webkit {
            BrowserExtensionManager.shared.didMove(tab, from: from, in: extensionWindow)
        }
        saveSession()
    }

    /// Opens a copy of a tab's current address right after it.
    func duplicate(_ id: UUID) {
        guard let source = tabs.first(where: { $0.id == id }) else { return }
        let next = tabs.firstIndex { $0.id == id }.flatMap { tabs.indices.contains($0 + 1) ? tabs[$0 + 1].id : nil }
        let copy = addTab(url: source.address)
        if let next { move(copy.id, to: next) }
    }

    /// Closes every tab except `id`.
    func closeOthers(than id: UUID) {
        for tab in tabs where tab.id != id { close(tab.id) }
        selectedID = id
    }

    enum CookieImportStatus: Equatable {
        case importing
        case imported(ChromeCookieImportReport)
        case failed(String)
    }

    /// Progress of the latest Chrome cookie import, shown as an overlay on the browser.
    var cookieImportStatus: CookieImportStatus?
    @ObservationIgnored private var cookieReloadNavigation: WKNavigation?

    /// The picker passes the original tab so selection changes cannot redirect an import.
    func importChromeCookies(
        into tab: WorkspaceBrowserTab,
        read: @escaping @Sendable () throws -> ChromeCookieReadResult
    ) async {
        guard cookieImportStatus != .importing else { return }
        let address = tab.address
        let store = tab.engine == .webkit ? tab.webView.configuration.websiteDataStore.httpCookieStore : nil
        cookieReloadNavigation = nil
        cookieImportStatus = .importing

        func checkDestination() -> Bool {
            guard activeEngine == tab.engine else {
                cookieImportStatus = .failed(String(localized: "The browser engine changed during import. No tab was reloaded."))
                return false
            }
            guard !tab.isClosed, tabs.contains(where: { $0 === tab }) else {
                cookieImportStatus = .failed(String(localized: "The destination tab closed during import. No other tab was reloaded."))
                return false
            }
            return true
        }

        guard checkDestination() else { return }
        let result: ChromeCookieReadResult
        do {
            result = try await Task.detached(priority: .userInitiated, operation: read).value
        } catch {
            guard checkDestination() else { return }
            cookieImportStatus = .failed(error.localizedDescription)
            return
        }
        guard checkDestination() else { return }
        var report = ChromeCookieImportReport(
            matched: result.matched, expired: result.expired, readable: result.cookies.count,
            isWebKit: store != nil
        )
        if let store {
            var written = [ChromeCookie]()
            for cookie in result.cookies {
                guard let converted = cookie.httpCookie else { continue }
                guard checkDestination() else { return }
                written.append(cookie)
                await store.setCookie(converted)
            }
            guard checkDestination() else { return }
            report.converted = written.count
            if !written.isEmpty {
                let stored = Dictionary(grouping: await store.allCookies(), by: \.domain)
                for cookie in written {
                    if stored[cookie.domain]?.contains(where: cookie.preserved(in:)) == true {
                        report.verified += 1
                    }
                }
            }
        } else {
            do {
                report.converted = try await ChromeBrowserService.shared.importCookies(result.cookies.filter(\.isSupported))
            } catch {
                guard checkDestination() else { return }
                // Avoid exposing a CDP error that might include the command arguments.
                cookieImportStatus = .failed(String(localized: "Chrome could not store the cookies. Try again or sign in on the site."))
                return
            }
        }
        guard checkDestination() else { return }
        if let address, report.skipped < report.matched {
            if tab.address != address {
                report.outcome = .pageChanged
            } else if tab.engine == .webkit {
                cookieReloadNavigation = tab.webView.reloadFromOrigin()
                if cookieReloadNavigation == nil { report.outcome = .reloadFailed }
            } else {
                tab.reload()
            }
        }
        cookieImportStatus = .imported(report)
    }

    fileprivate func completeCookieReload(_ navigation: WKNavigation?, outcome: ChromeCookieImportReport.Outcome) {
        guard let navigation, navigation === cookieReloadNavigation else { return }
        cookieReloadNavigation = nil
        if case .imported(var report) = cookieImportStatus {
            report.outcome = outcome
            cookieImportStatus = .imported(report)
        }
    }

    static func webAddress(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("/"), !text.contains("\n") else { return nil }
        var components: URLComponents?
        let entered = URLComponents(string: text)
        if let scheme = entered?.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            components = entered
        } else {
            // Foundation treats localhost:3000 as a URL scheme.
            let authority = text.prefix { !"/?#".contains($0) }
            if !authority.hasPrefix("["), let colon = authority.firstIndex(of: ":") {
                let port = authority[authority.index(after: colon)...]
                guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return nil }
            }
            components = URLComponents(string: "https://" + text)
            if let host = components?.host?.lowercased(),
               host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
                || host.hasPrefix("127.") || host == "0.0.0.0" || host == "[::1]" || host == "::1" {
                components?.scheme = "http"
            }
        }
        guard let url = components?.url, isWebURL(url) else { return nil }
        return url
    }

    static func isWebURL(_ url: URL) -> Bool {
        guard let host = url.host, !host.isEmpty, !host.contains(where: \.isWhitespace) else { return false }
        return ["https", "http"].contains(url.scheme?.lowercased())
    }
}

/// Each tab retains its rendering view (WebKit or Chrome CDP controller),
/// including history, scroll position, and page state.
@MainActor
final class WorkspaceBrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    let engine: BrowserEngineKind
    private(set) var isClosed = false
    weak var agentSession: AgentBrowserSession? {
        didSet { objectWillChange.send() }
    }
    let webView: WKWebView
    let chromeController: ChromeTabController?
    @Published private(set) var requestedURL: URL?
    @Published private(set) var failure: String?
    private(set) var restorableAddress: URL?
    private var navigation: WKNavigation?
    private var observedWebURL: URL?
    private(set) weak var browser: WorkspaceBrowser?
    private var observations: [NSKeyValueObservation] = []

    var isLoading: Bool {
        chromeController?.isLoading ?? webView.isLoading
    }

    enum PasskeyAccess { case authorized, denied, unavailable }

    var passkeyURL: URL? {
        guard !isClosed, browser?.selectedTab === self, agentSession == nil, !isLoading, failure == nil,
              let url = address, url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    // WebKit owns registration, sign-in, origin checks, and the system picker.
    // Associated domains can already be available without browser-wide permission.
    func requestPasskeyAccess() async -> PasskeyAccess {
        guard engine == .webkit, let url = passkeyURL else { return .unavailable }
        if await hasPlatformAuthenticator() { return .authorized }
        let entitlement = "com.apple.developer.web-browser.public-key-credential" as CFString
        guard passkeyURL == url, let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, entitlement, nil) as? Bool == true else { return .unavailable }
        let manager = ASAuthorizationWebBrowserPublicKeyCredentialManager()
        var state = manager.authorizationStateForPlatformCredentials
        if state == .notDetermined {
            state = await manager.requestAuthorizationForPublicKeyCredentials()
        }
        guard state == .authorized else { return .denied }
        guard passkeyURL == url, await hasPlatformAuthenticator() else { return .unavailable }
        return .authorized
    }

    private func hasPlatformAuthenticator() async -> Bool {
        let available = try? await webView.callAsyncJavaScript(
            "return await window.PublicKeyCredential?.isUserVerifyingPlatformAuthenticatorAvailable()",
            arguments: [:], in: nil, contentWorld: .defaultClient
        )
        return available as? Bool == true
    }

    var canGoBack: Bool {
        chromeController?.canGoBack ?? webView.canGoBack
    }

    var canGoForward: Bool {
        chromeController?.canGoForward ?? webView.canGoForward
    }

    var address: URL? {
        if let chromeController {
            return failure != nil ? requestedURL : chromeController.url ?? requestedURL
        }
        return failure != nil ? requestedURL : webView.url ?? requestedURL
    }

    var title: String {
        if let chromeController {
            if let title = chromeController.title, !title.isEmpty { return title }
            return address?.host ?? String(localized: "New tab")
        }
        if let title = webView.title, !title.isEmpty { return title }
        return address?.host ?? String(localized: "New tab")
    }

    init(configuration: WKWebViewConfiguration, browser: WorkspaceBrowser) {
        self.engine = .webkit
        self.browser = browser
        self.chromeController = nil
        // A tab may navigate before SwiftUI mounts it. Canvas and video players
        // often measure the viewport just once, during document startup.
        let previousSize = browser.selectedTab?.webView.bounds.size ?? .zero
        let size = previousSize.width > 0 && previousSize.height > 0
            ? previousSize : CGSize(width: 1024, height: 768)
        configuration.preferences.isElementFullscreenEnabled = true
        webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        observations = [observe(\.url, .URL), observe(\.title, .title), observe(\.isLoading, .loading),
                        observe(\.estimatedProgress), observe(\.canGoBack), observe(\.canGoForward)]
    }

    init(chromeIn browser: WorkspaceBrowser) {
        self.engine = .chrome
        self.browser = browser
        let controller = ChromeTabController()
        self.chromeController = controller
        self.webView = WKWebView(frame: .zero)
        super.init()
        controller.onStateChange = { [weak self] in
            guard let self else { return }
            self.failure = self.chromeController?.failure
            self.objectWillChange.send()
        }
        controller.onNavigation = { [weak self] in self?.agentSession?.didNavigate() }
        controller.onURLCommit = { [weak self] url in
            self?.rememberAddress(url)
        }
        controller.onPopupURL = { [weak self] url in
            guard self?.agentSession == nil else { return }
            self?.browser?.addTab(url: url)
        }
    }

    private func observe<Value>(_ keyPath: KeyPath<WKWebView, Value>,
                                _ changes: WKWebExtension.TabChangedProperties = []) -> NSKeyValueObservation {
        webView.observe(keyPath) { [weak self] _, _ in
            guard let tab = self else { return }
            Task { @MainActor in
                tab.objectWillChange.send()
                if changes.contains(.URL) { tab.rememberWebViewAddress() }
                if !changes.isEmpty, tab.browser != nil { BrowserExtensionManager.shared.didChange(tab, changes) }
            }
        }
    }

    func load(_ url: URL) {
        requestedURL = url
        failure = nil
        if let chromeController {
            chromeController.load(url)
            rememberAddress(url)
            return
        }
        observedWebURL = webView.url
        navigation = webView.load(URLRequest(url: url))
        rememberAddress(url)
    }

    private func rememberWebViewAddress() {
        let url = webView.url
        guard url != observedWebURL else { return }
        if observedWebURL != nil { agentSession?.didNavigate() }
        observedWebURL = url
        if let url, failure == nil { rememberAddress(url) }
    }

    private func rememberAddress(_ url: URL?) {
        let address = url.flatMap { WorkspaceBrowser.isWebURL($0) ? $0 : nil }
        guard restorableAddress != address else { return }
        restorableAddress = address
        browser?.saveSession()
    }

    func reload() {
        if let chromeController {
            if let requestedURL, failure != nil { load(requestedURL) }
            else { chromeController.reload() }
            return
        }
        if let requestedURL, failure != nil { load(requestedURL) }
        else { webView.reload() }
    }

    func stopLoading() {
        if let chromeController {
            chromeController.stopLoading()
        } else {
            webView.stopLoading()
        }
    }

    func goBack() {
        if let chromeController {
            chromeController.goBack()
        } else {
            webView.goBack()
        }
    }

    func goForward() {
        if let chromeController {
            chromeController.goForward()
        } else {
            webView.goForward()
        }
    }

    func takeSnapshot() async throws -> NSImage? {
        if let chromeController {
            return try await chromeController.takeSnapshot()
        }
        return try await webView.takeSnapshot(configuration: nil)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        agentSession?.end()
        if let chromeController {
            chromeController.close()
        }
        observations.removeAll()
        webView.uiDelegate = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        agentSession?.didNavigate()
        self.navigation = navigation
        failure = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard navigation === self.navigation, let url = webView.url else { return }
        observedWebURL = url
        rememberAddress(url)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFailure(error, for: navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleFailure(error, for: navigation)
    }

    private func handleFailure(_ error: Error, for navigation: WKNavigation?) {
        browser?.completeCookieReload(navigation, outcome: .reloadFailed)
        let error = error as NSError
        guard navigation === self.navigation, !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) else { return }
        requestedURL = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? webView.url ?? requestedURL
        failure = error.localizedDescription
        rememberAddress(requestedURL)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse {
            let outcome: ChromeCookieImportReport.Outcome = switch http.statusCode {
            case 401, 403: .siteDenied(http.statusCode)
            case 400...599: .reloadFailed
            default: .complete
            }
            browser?.completeCookieReload(navigation, outcome: outcome)
        }
        return response.canShowMIMEType ? .allow : .cancel
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        requestedURL = webView.url ?? requestedURL
        failure = String(localized: "The page stopped responding.")
        rememberAddress(requestedURL)
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        let host = challenge.protectionSpace.host.lowercased()
        guard RunProxyRequest.isValidLocalhostHostname(host),
              let caDER = try? await RunRouteTLSAuthority.shared.caCertificateDER(),
              await RunRouteTLSAuthority.verifyServerTrust(trust, host: host, caDER: caDER) else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if WorkspaceBrowser.isWebURL(url) || url.absoluteString == "about:blank" { return .allow }
        if BrowserExtensionManager.shared.isExtensionURL(url) { return .allow }
        // A user click may present the pairing sheet. Never load a custom scheme in WebKit.
        if agentSession == nil, action.navigationType == .linkActivated,
           action.sourceFrame.isMainFrame, action.targetFrame?.isMainFrame == true,
           let browser, browser.selectedID == id, browser.browserLink == nil {
            if let link = FlowcySetupLink(url) {
                browser.browserLink = link
            } else if let link = ThreadDeepLink(url) {
                browser.threadLink = link
            }
        }
        if action.targetFrame?.isMainFrame == false, ["about", "data", "blob"].contains(url.scheme) { return .allow }
        return .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard agentSession == nil, action.targetFrame == nil, let url = action.request.url,
              WorkspaceBrowser.isWebURL(url) || url.absoluteString == "about:blank"
                || BrowserExtensionManager.shared.isExtensionURL(url) else { return nil }
        // WebKit completes the original request in this view, preserving POST bodies and window.opener.
        return browser?.addTab(configuration: configuration).webView
    }

    func webViewDidClose(_ webView: WKWebView) { browser?.close(id) }
}

/// Exposes a workspace tab to browser extensions (`chrome.tabs`, content scripts, actions).
extension WorkspaceBrowserTab: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { browser?.extensionWindow }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { engine == .webkit ? webView : nil }
    func title(for context: WKWebExtensionContext) -> String? { title }
    func url(for context: WKWebExtensionContext) -> URL? { address }
    func pendingURL(for context: WKWebExtensionContext) -> URL? { isLoading ? requestedURL : nil }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !isLoading }
    func isSelected(for context: WKWebExtensionContext) -> Bool { browser?.selectedID == id }
    func size(for context: WKWebExtensionContext) -> CGSize { webView.bounds.size }
    func zoomFactor(for context: WKWebExtensionContext) -> Double { webView.pageZoom }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext,
                       completionHandler: @escaping ((any Error)?) -> Void) {
        webView.pageZoom = zoomFactor
        completionHandler(nil)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        load(url)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if fromOrigin && engine == .webkit { webView.reloadFromOrigin() } else { reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.selectedID = id
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.close(id)
        completionHandler(nil)
    }

    func takeSnapshot(using configuration: WKSnapshotConfiguration, for context: WKWebExtensionContext,
                      completionHandler: @escaping (NSImage?, (any Error)?) -> Void) {
        if engine == .chrome {
            Task {
                do {
                    completionHandler(try await takeSnapshot(), nil)
                } catch {
                    completionHandler(nil, error)
                }
            }
            return
        }
        webView.takeSnapshot(with: configuration) { image, error in completionHandler(image, error) }
    }
}
