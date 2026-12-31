import AppKit
import Observation
import QuartzCore
import RxCodeCore
import SwiftUI

// MARK: - Scroll-to-Expand Accumulator

/// Accumulates vertical scroll-wheel deltas while the Agent menu bar popover is
/// minimized so a deliberate downward scroll (or pull-down gesture) expands it.
struct AgentMenuBarScrollAccumulator: Sendable {
    var accumulatedDeltaY: CGFloat = 0
    var lastEventAt: Date?
    var cooldownUntil: Date?

    mutating func record(deltaY: CGFloat, isPrecise: Bool, now: Date = .now) -> Bool {
        if let cooldownUntil, now < cooldownUntil {
            return false
        }
        if let lastEventAt, now.timeIntervalSince(lastEventAt) > 0.25 {
            accumulatedDeltaY = 0
        }
        lastEventAt = now
        let scaled = isPrecise ? deltaY : deltaY * 10
        accumulatedDeltaY += scaled
        // Natural scrolling down yields negative deltaY; pulling down yields positive deltaY.
        if accumulatedDeltaY <= -18 || accumulatedDeltaY >= 24 {
            accumulatedDeltaY = 0
            return true
        }
        return false
    }

    mutating func reset(cooldown: TimeInterval = 0, now: Date = .now) {
        accumulatedDeltaY = 0
        lastEventAt = nil
        cooldownUntil = cooldown > 0 ? now.addingTimeInterval(cooldown) : nil
    }
}

// MARK: - Floating Non-Activating Panel

@MainActor
private final class AgentMenuBarPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

// MARK: - Agent Menu Bar Controller

@MainActor
@Observable
final class AgentMenuBarController: NSObject {
    static let shared = AgentMenuBarController()

    static let panelWidth: CGFloat = 384
    static let minimizedHeight: CGFloat = 152
    static let maxExpandedHeight: CGFloat = 580

    enum DisplayMode { case compact, expanded }

    private(set) var isPresented = false
    // Keep the current content mounted until the panel finishes fading out.
    private(set) var displayedMode: DisplayMode?
    var isExpanded: Bool { isPresented && displayedMode == .expanded }
    private(set) var expandedHeight = maxExpandedHeight
    private(set) var isPresentingModal = false

    @ObservationIgnored private weak var workspaceManager: WorkspaceManager?
    @ObservationIgnored private weak var settingsNavigation: SettingsNavigation?
    @ObservationIgnored private let preferences: AgentMenuBarPreferences

    @ObservationIgnored private var statusItem: NSStatusItem?
    @ObservationIgnored private var badgeView: AgentMenuBarBadgeView?
    @ObservationIgnored private var panel: AgentMenuBarPanel?
    @ObservationIgnored private var hostingController: NSHostingController<AnyView>?
    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private var globalMouseMonitor: Any?
    @ObservationIgnored private var localMouseMonitor: Any?
    @ObservationIgnored private var localScrollMonitor: Any?
    @ObservationIgnored private var scrollAccumulator = AgentMenuBarScrollAccumulator()
    @ObservationIgnored private var transitionGeneration = 0
    @ObservationIgnored private let viewedChatID = UUID()
    @ObservationIgnored private lazy var templateIcon = AgentMenuBarIconRenderer.makeTemplateIcon()

    init(preferences: AgentMenuBarPreferences? = nil) {
        self.preferences = preferences ?? .shared
        super.init()
    }

    var appState: AppState? { workspaceManager?.frontmostAppState }

    var selectedAgent: AgentProfile? {
        guard let appState else { return nil }
        return preferences.resolvedAgent(in: appState.agentProfiles)
    }

    var unreadCount: Int {
        appState?.totalUnreadAgentMessageCount ?? 0
    }

    func bind(to workspaceManager: WorkspaceManager, settingsNavigation: SettingsNavigation? = nil) {
        self.workspaceManager = workspaceManager
        if let settingsNavigation {
            self.settingsNavigation = settingsNavigation
        }
        guard !AppSupport.isTestProcess && !AppSupport.isScreenshotCapture else { return }
        startObserving()
        syncStatusItem()
    }

    func attachSettingsNavigation(_ settingsNavigation: SettingsNavigation) {
        self.settingsNavigation = settingsNavigation
    }

    private func startObserving() {
        observationTask?.cancel()
        observationTask = Task { @MainActor [weak self] in
            let snapshots = Observations { [weak self] () -> StatusSnapshot in
                guard let self else { return StatusSnapshot() }
                let app = self.workspaceManager?.frontmostAppState
                let profiles = app?.agentProfiles ?? []
                let resolved = self.preferences.resolvedAgent(in: profiles)
                return StatusSnapshot(
                    enabled: self.preferences.isEnabled,
                    workspaceID: self.workspaceManager?.frontmostWorkspaceID ?? "",
                    selectedAgentID: resolved?.id,
                    agentName: resolved?.displayName,
                    unreadCount: app?.totalUnreadAgentMessageCount ?? 0
                )
            }
            var previous: StatusSnapshot?
            for await snapshot in snapshots {
                guard !Task.isCancelled, let self else { return }
                guard snapshot != previous else { continue }
                previous = snapshot
                self.syncStatusItem()
                if self.isPresented {
                    self.syncViewedChatState()
                }
            }
        }
    }

    private struct StatusSnapshot: Equatable {
        var enabled = false
        var workspaceID = ""
        var selectedAgentID: UUID?
        var agentName: String?
        var unreadCount = 0
    }

    // MARK: - Status Item Management

    private func syncStatusItem() {
        guard !AppSupport.isTestProcess && !AppSupport.isScreenshotCapture else { return }
        guard preferences.isEnabled else {
            close()
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
                self.badgeView = nil
            }
            return
        }

        let item: NSStatusItem
        if let existing = statusItem {
            item = existing
        } else {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = item
            if let button = item.button {
                button.image = templateIcon
                button.imageScaling = .scaleProportionallyDown
                button.imagePosition = .imageOnly
                button.target = self
                button.action = #selector(handleStatusItemClick(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                let badge = AgentMenuBarBadgeView(frame: .zero)
                button.addSubview(badge)
                badgeView = badge
            }
        }

        updateStatusButton(item: item)
    }

    private func updateStatusButton(item: NSStatusItem) {
        guard let button = item.button else { return }
        let count = unreadCount
        let agentName = selectedAgent?.displayName ?? String(localized: "Agent")
        if count > 0 {
            button.toolTip = String(localized: "\(agentName) — \(count) unread")
            button.setAccessibilityLabel(String(localized: "\(agentName), \(count) unread messages"))
        } else {
            button.toolTip = agentName
            button.setAccessibilityLabel(agentName)
        }

        badgeView?.setCount(count)
        if let badge = badgeView, !badge.isHidden {
            let extra = max(8, badge.frame.width - 4)
            item.length = 26 + extra
            let x = max(14, button.bounds.width - badge.frame.width - 1)
            let y = max(2, button.bounds.height - badge.frame.height - 2)
            badge.frame.origin = NSPoint(x: x, y: y)
        } else {
            item.length = 28
        }
        button.highlight(isPresented)
    }

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showContextMenu(from: sender)
            return
        }
        togglePopover()
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        if let appState, !appState.agentProfiles.isEmpty {
            let currentID = selectedAgent?.id
            for agent in appState.agentProfiles {
                let unread = appState.unreadAgentMessageCount(for: agent.id)
                let title = unread > 0 ? "\(agent.displayName) (\(unread))" : agent.displayName
                let item = NSMenuItem(title: title, action: #selector(selectAgentFromMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = agent.id
                item.state = agent.id == currentID ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let openApp = NSMenuItem(title: String(localized: "Open in Flowcy"), action: #selector(openInMainWindowAction), keyEquivalent: "")
        openApp.target = self
        menu.addItem(openApp)

        let settings = NSMenuItem(title: String(localized: "Menu Bar Settings…"), action: #selector(openSettingsAction), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let hide = NSMenuItem(title: String(localized: "Hide Agent Menu Bar Item"), action: #selector(hideMenuBarItemAction), keyEquivalent: "")
        hide.target = self
        menu.addItem(hide)

        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func selectAgentFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        selectAgent(id)
    }

    @objc private func openInMainWindowAction() {
        openSelectedAgentInMainWindow()
    }

    @objc private func openSettingsAction() {
        close()
        NSApp.activate(ignoringOtherApps: true)
        settingsNavigation?.open(.general, section: .menuBar)
    }

    @objc private func hideMenuBarItemAction() {
        preferences.isEnabled = false
    }

    // MARK: - Popover Lifecycle

    func togglePopover() {
        if isPresented {
            close(animated: true)
        } else {
            open()
        }
    }

    func open() {
        guard !isPresented, let workspaceManager else { return }
        let panel = ensurePanel(workspaceManager: workspaceManager)
        transitionGeneration &+= 1
        displayedMode = .compact
        panel.ignoresMouseEvents = false
        scrollAccumulator.reset()
        let frame = openingFrame()
        panel.setFrame(frame, display: false)
        isPresented = true
        panel.makeKeyAndOrderFront(nil)
        animatePanel(appearing: true)
        statusItem?.button?.highlight(true)
        installEventMonitors()
    }

    private func animatePanel(appearing: Bool) {
        let layer = hostingController?.view.layer
        let previousKey = appearing ? "agentExit" : "agentEntrance"
        let current = layer?.animation(forKey: previousKey) == nil ? nil : layer?.presentation()
        layer?.removeAnimation(forKey: previousKey)
        guard let layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            if !appearing { finishClosing() }
            return
        }
        let group = CAAnimationGroup()
        group.duration = appearing ? 0.18 : 0.15
        group.timingFunction = CAMediaTimingFunction(name: appearing ? .easeOut : .easeIn)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.duration = group.duration
        fade.fromValue = current?.opacity ?? (appearing ? 0 : 1)
        fade.toValue = appearing ? 1 : 0
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.duration = group.duration
        scale.fromValue = current?.transform.m11 ?? (appearing ? 0.92 : 1)
        scale.toValue = appearing ? 1 : 0.92
        group.animations = [fade, scale]
        if appearing {
            layer.add(group, forKey: "agentEntrance")
        } else {
            let generation = transitionGeneration
            group.fillMode = .forwards
            group.isRemovedOnCompletion = false
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.transitionGeneration == generation else { return }
                    self.finishClosing()
                }
            }
            layer.add(group, forKey: "agentExit")
            CATransaction.commit()
        }
    }

    func close(animated: Bool = false) {
        guard isPresented || panel?.isVisible == true else { return }
        isPresented = false
        isPresentingModal = false
        transitionGeneration &+= 1
        scrollAccumulator.reset()
        removeEventMonitors()
        if let appState {
            appState.setViewedChat(nil, for: viewedChatID)
        }
        statusItem?.button?.highlight(false)
        panel?.ignoresMouseEvents = true
        if animated {
            animatePanel(appearing: false)
        } else {
            finishClosing()
        }
    }

    private func finishClosing() {
        panel?.orderOut(nil)
        hostingController?.view.layer?.removeAnimation(forKey: "agentExit")
        displayedMode = nil
    }

    func setExpanded(_ expanded: Bool, animated: Bool = true) {
        guard isPresented, let panel else { return }
        guard isExpanded != expanded else { return }
        scrollAccumulator.reset(cooldown: expanded ? 0 : 0.35)
        transitionGeneration &+= 1
        let generation = transitionGeneration
        var target = panel.frame
        let height = expanded ? expandedHeight : Self.minimizedHeight
        target.origin.y = target.maxY - height
        target.size.height = height

        // Give SwiftUI room to reveal the conversation. Resize the window just
        // once, before expanding or after the visible surface has collapsed.
        if expanded, panel.frame != target {
            panel.setFrame(target, display: false)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(animate ? .smooth(duration: expanded ? 0.24 : 0.2) : nil, completionCriteria: .removed) {
            displayedMode = expanded ? .expanded : .compact
        } completion: { [weak self, weak panel] in
            guard !expanded else { return }
            // SwiftUI can deliver completion during layout. Resizing the window
            // there would start a second layout pass on the same hosting view.
            DispatchQueue.main.async { [weak self, weak panel] in
                guard self?.transitionGeneration == generation else { return }
                panel?.setFrame(target, display: false)
            }
        }
        syncViewedChatState()
    }

    func selectAgent(_ id: UUID) {
        preferences.selectedAgentID = id
        syncViewedChatState()
        if let item = statusItem {
            updateStatusButton(item: item)
        }
    }

    func syncViewedChatState() {
        guard let appState else { return }
        guard isPresented, isExpanded, let agent = selectedAgent else {
            appState.setViewedChat(nil, for: viewedChatID)
            return
        }
        if let sessionID = appState.agentConversationSummary(agent)?.id {
            appState.setViewedChat(sessionID, for: viewedChatID)
        } else {
            appState.setViewedChat(nil, for: viewedChatID)
            appState.markAgentMessagesRead(for: agent.id)
        }
    }

    func openSelectedAgentInMainWindow() {
        let agentID = selectedAgent?.id
        close()
        NSApp.activate(ignoringOtherApps: true)
        guard let appState else { return }
        if let window = appState.registeredWindows().first {
            if let agentID {
                appState.openAgentConversation(agentID, in: window)
            } else {
                window.generalRoute = .agents
            }
        }
        for nsWindow in NSApp.windows where nsWindow.isVisible && !(nsWindow is NSPanel) {
            nsWindow.makeKeyAndOrderFront(nil)
            break
        }
    }

    func openSettings() {
        openSettingsAction()
    }

    func presentFilePicker(completion: @escaping ([URL]) -> Void) {
        isPresentingModal = true
        let openPanel = NSOpenPanel()
        openPanel.allowsMultipleSelection = true
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPresentingModal = false
                if response == .OK {
                    completion(openPanel.urls)
                }
                if self.isPresented {
                    self.panel?.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    // MARK: - Panel Construction & Geometry

    private func ensurePanel(workspaceManager: WorkspaceManager) -> AgentMenuBarPanel {
        if let panel { return panel }
        let newPanel = AgentMenuBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.minimizedHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.isOpaque = false
        newPanel.animationBehavior = .none
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.isMovable = false
        newPanel.level = .floating
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        newPanel.hidesOnDeactivate = false
        newPanel.onEscape = { [weak self] in self?.close() }

        let rootView = AgentMenuBarPopoverView(
            controller: self,
            workspaceManager: workspaceManager,
            preferences: preferences
        )
        let hosting = NSHostingController(rootView: AnyView(rootView))
        hosting.sizingOptions = []
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        newPanel.contentViewController = hosting
        hostingController = hosting
        panel = newPanel
        return newPanel
    }

    private func openingFrame() -> NSRect {
        let buttonFrame = statusItem?.button?.window?.frame
        let screen = buttonFrame.flatMap { rect in
            NSScreen.screens.first { $0.frame.intersects(rect) }
        } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let width = min(Self.panelWidth, max(320, visible.width - 20))
        let topY = buttonFrame.map { min(visible.maxY - 4, $0.minY - 6) } ?? visible.maxY - 8
        expandedHeight = min(Self.maxExpandedHeight, max(Self.minimizedHeight, floor(topY - visible.minY - 10)))

        let desiredX: CGFloat
        if let buttonFrame {
            desiredX = buttonFrame.midX - width / 2
        } else {
            desiredX = visible.maxX - width - 16
        }
        let clampedX = min(max(visible.minX + 10, desiredX), max(visible.minX + 10, visible.maxX - width - 10))
        let clampedY = max(visible.minY + 10, topY - Self.minimizedHeight)
        return NSRect(x: round(clampedX), y: round(clampedY), width: round(width), height: Self.minimizedHeight)
    }

    // MARK: - Event Monitors (Outside Click + Scroll-to-Expand)

    func dismissIfOutside(_ event: NSEvent, statusWindow: NSWindow?) {
        guard isPresented, !isPresentingModal, let panel else { return }
        let eventWindow = event.window
        if eventWindow === panel { return }
        // macOS can deliver the status item's mouse-down without its window.
        // Let the button toggle once on mouse-up, even for those clicks.
        if let statusWindow {
            let point = eventWindow?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
            if eventWindow === statusWindow || statusWindow.frame.contains(point) { return }
        }
        // Keep menus/popovers spawned inside our panel open.
        if let eventWindow, eventWindow.parent === panel || eventWindow.level.rawValue > panel.level.rawValue {
            return
        }
        close()
    }

    private func installEventMonitors() {
        removeEventMonitors()

        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        let handleMouseDown: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            self.dismissIfOutside(event, statusWindow: self.statusItem?.button?.window)
        }
        if !AppSupport.isUnitTesting {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown, handler: handleMouseDown)
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDown) { event in
            handleMouseDown(event)
            return event
        }

        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] event in
            guard let self, self.isPresented, !self.isExpanded, let panel = self.panel,
                  event.window === panel else { return event }
            if event.phase == .ended || event.phase == .cancelled {
                self.scrollAccumulator.reset()
                return event
            }
            // Don't hijack scrolling inside a multi-line text input view.
            if let contentView = panel.contentView,
               let hit = contentView.hitTest(event.locationInWindow),
               hit is NSTextView,
               let scrollView = hit.enclosingScrollView,
               let doc = scrollView.documentView,
               doc.bounds.height > scrollView.contentView.bounds.height + 2 {
                return event
            }
            if self.scrollAccumulator.record(deltaY: event.scrollingDeltaY, isPrecise: event.hasPreciseScrollingDeltas) {
                self.setExpanded(true, animated: true)
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let localScrollMonitor { NSEvent.removeMonitor(localScrollMonitor) }
        globalMouseMonitor = nil
        localMouseMonitor = nil
        localScrollMonitor = nil
    }
}
