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

// MARK: - Menu Bar Icon & Badge

enum AgentMenuBarBadgeFormatter {
    static func text(for count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : "\(count)"
    }
}

@MainActor
enum AgentMenuBarIconRenderer {
    /// Template mascot cloud icon with happy `^ ^` eyes (adapts natively to
    /// macOS light and dark menu bars).
    static func makeTemplateIcon() -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()

            // Fluffy cloud outline built from smooth tangent arcs.
            let cloud = NSBezierPath()
            cloud.lineWidth = 1.65
            cloud.lineJoinStyle = .round
            cloud.lineCapStyle = .round

            // Bottom-left lobe -> top-left -> top-center -> top-right -> right -> bottom-right -> bottom
            cloud.move(to: NSPoint(x: 6.0, y: 3.8))
            cloud.curve(to: NSPoint(x: 2.3, y: 8.6),
                        controlPoint1: NSPoint(x: 3.1, y: 3.8),
                        controlPoint2: NSPoint(x: 1.6, y: 6.2))
            cloud.curve(to: NSPoint(x: 5.5, y: 13.0),
                        controlPoint1: NSPoint(x: 1.8, y: 11.1),
                        controlPoint2: NSPoint(x: 3.4, y: 13.0))
            cloud.curve(to: NSPoint(x: 11.4, y: 15.1),
                        controlPoint1: NSPoint(x: 6.3, y: 15.3),
                        controlPoint2: NSPoint(x: 9.8, y: 16.0))
            cloud.curve(to: NSPoint(x: 16.0, y: 12.6),
                        controlPoint1: NSPoint(x: 13.7, y: 15.1),
                        controlPoint2: NSPoint(x: 15.9, y: 14.2))
            cloud.curve(to: NSPoint(x: 17.5, y: 7.4),
                        controlPoint1: NSPoint(x: 18.2, y: 11.5),
                        controlPoint2: NSPoint(x: 18.6, y: 8.8))
            cloud.curve(to: NSPoint(x: 13.6, y: 3.6),
                        controlPoint1: NSPoint(x: 17.4, y: 4.8),
                        controlPoint2: NSPoint(x: 15.7, y: 3.5))
            cloud.curve(to: NSPoint(x: 6.0, y: 3.8),
                        controlPoint1: NSPoint(x: 11.4, y: 2.3),
                        controlPoint2: NSPoint(x: 8.0, y: 2.5))
            cloud.close()
            cloud.stroke()

            // Left happy `^` eye
            let leftEye = NSBezierPath()
            leftEye.lineWidth = 1.55
            leftEye.lineCapStyle = .round
            leftEye.lineJoinStyle = .round
            leftEye.move(to: NSPoint(x: 6.6, y: 9.2))
            leftEye.line(to: NSPoint(x: 7.9, y: 10.6))
            leftEye.line(to: NSPoint(x: 9.1, y: 9.4))
            leftEye.stroke()

            // Right happy `^` eye
            let rightEye = NSBezierPath()
            rightEye.lineWidth = 1.55
            rightEye.lineCapStyle = .round
            rightEye.lineJoinStyle = .round
            rightEye.move(to: NSPoint(x: 11.0, y: 9.8))
            rightEye.line(to: NSPoint(x: 12.4, y: 11.3))
            rightEye.line(to: NSPoint(x: 13.7, y: 10.0))
            rightEye.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Draw the count directly. Even a hidden NSTextField makes AppKit continuously
/// refresh the status item's snapshots on macOS 27.
@MainActor
final class AgentMenuBarBadgeView: NSView {
    private var label: NSAttributedString?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setCount(_ count: Int) {
        let text = AgentMenuBarBadgeFormatter.text(for: count)
        guard text != label?.string else { return }
        guard let text else {
            label = nil
            isHidden = true
            return
        }

        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: NSColor.white
        ])
        self.label = label
        let height: CGFloat = 12.5
        let horizontalPadding: CGFloat = text.count == 1 ? 3 : 4
        let width = max(height, ceil(label.size().width) + horizontalPadding * 2)
        frame.size = NSSize(width: width, height: height)
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let label else { return }
        let rect = bounds.insetBy(dx: 0.25, dy: 0.25)
        let pill = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor.systemRed.setFill()
        pill.fill()
        NSColor.black.withAlphaComponent(0.18).setStroke()
        pill.lineWidth = 0.5
        pill.stroke()

        let size = label.size()
        label.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2 - 0.3))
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

        let openApp = NSMenuItem(title: String(localized: "Open in RxCode"), action: #selector(openInMainWindowAction), keyEquivalent: "")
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
