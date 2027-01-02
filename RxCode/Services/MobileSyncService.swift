import Foundation
import AppKit
import Combine
import CryptoKit
import RxCodeCore
import RxCodeSync
import os.log

/// Bridges the desktop app to paired mobile devices over the E2E-encrypted
/// relay channel. Owns the long-term `DeviceIdentity`, the `SyncClient`, and
/// the persistent paired-device list.
@MainActor
final class MobileSyncService: ObservableObject {

    static let shared = MobileSyncService()

    @Published var pairedDevices: [PairedDevice] = []
    @Published var connectionState: RelayClient.ConnectionState = .disconnected
    @Published var isPairing: Bool = false
    @Published var pendingPairing: PairRequestPayload?
    @Published var relayURL: URL
    @Published var savedRelayServers: [SavedRelayServer] = []
    /// Connection state per relay server (keyed by SavedRelayServer.id).
    @Published var relayConnectionStates: [UUID: RelayClient.ConnectionState] = [:]

    @Published var awakeMode = MobileAwakeMode(
        rawValue: UserDefaults.standard.string(forKey: MobileAwakeMode.defaultsKey) ?? ""
    ) ?? .pluggedIn {
        didSet { UserDefaults.standard.set(awakeMode.rawValue, forKey: MobileAwakeMode.defaultsKey) }
    }
    private let power = MobileSyncPower()
    private var powerObservation: AnyCancellable?
    private var wakeObservation: AnyCancellable?

    let logger = Logger(subsystem: "com.idealapp.RxCode", category: "MobileSync")
    let identity: DeviceIdentity
    var client: SyncClient
    /// Additional clients for multi-relay support (keyed by SavedRelayServer.id).
    var additionalClients: [UUID: SyncClient] = [:]
    var additionalEventTasks: [UUID: Task<Void, Never>] = [:]
    var browserViewers: [String: BrowserFeedSender] = [:]
    var browserGenerations: [String: UInt64] = [:]
    // Capabilities are renegotiated on each connection, never inferred from a saved pairing.
    var compactPeers = Set<String>()
    var readingPeers = Set<String>()
    var preparingRequestedWorkspaces = Set<String>()
    var deferredWorkspaces = Set<String>()
    var deferredHubs = Set<String>()

    /// Keep only an invalidation while a peer is reading. Construct fresh data
    /// once on leaving the chat, never a backlog of snapshots.
    func deferWorkspaceIfReading(_ peer: String) -> Bool {
        guard readingPeers.contains(peer) else { return false }
        deferredWorkspaces.insert(peer)
        return true
    }

    func finishReading(_ peer: String) {
        readingPeers.remove(peer)
        let workspace = deferredWorkspaces.remove(peer) != nil
        let hub = deferredHubs.remove(peer) != nil
        guard workspace || hub else { return }
        NotificationCenter.default.post(name: .mobileSyncSnapshotRequested, object: nil,
                                        userInfo: ["from": peer, "deferred": true, "hubOnly": !workspace])
    }

    var lastHubByPeer: [String: AgentHubUpdatePayload] = [:]

    func clearSyncState(for peer: String) {
        subscribedSessions[peer] = nil
        compactPeers.remove(peer)
        readingPeers.remove(peer)
        deferredWorkspaces.remove(peer)
        deferredHubs.remove(peer)
        lastHubByPeer[peer] = nil
    }

    var subscribedSessions: [String: String] = [:]
    lazy var voiceCalls = DesktopVoiceCallHost(sync: self)
    var eventTask: Task<Void, Never>?
    /// Periodically pings paired peers we believe to be offline so an idle
    /// mobile that has come back online is detected without waiting for it to
    /// send something inbound. Started in `start()`, cancelled in `stop()`.
    var presenceProbeTask: Task<Void, Never>?
    /// Spacing between probe pings. One ping per offline peer per tick.
    static let presenceProbeInterval: TimeInterval = 60
    var pairingToken: PairingToken?
    var pairingContinuation: CheckedContinuation<PairingOutcome, Never>?
    /// The relay server ID currently being used for pairing.
    var pairingRelayServerID: UUID?

    /// The single AppState reference is set in init order from RxCodeApp,
    /// because AppState owns the storage layer and the streaming loop.
    weak var appState: AnyObject?

    // MARK: - Live Activity & widget state

    /// Resolves a project's display name for Live Activity attributes. Set by
    /// `AppState` after initialization; `nil` before that.
    var projectNameResolver: (@MainActor (UUID) -> String?)?
    /// Supplies the current Claude Code / Codex usage for the widget
    /// background push. Set by `AppState`; `nil` before that.
    var usageCardsProvider: (@MainActor () -> [UsageWidgetCardPayload])?
    var usageSnapshotProvider: (@MainActor () -> (
        cc: Double?,
        ccWeekly: Double?,
        codex: Double?,
        codexWeekly: Double?
    ))?

    /// Pure state machine behind the aggregate Live Activity — the tracked-job
    /// list and the streaming-session set. The folding logic lives here so it
    /// can be unit-tested without the service's networking; this service layers
    /// the throttled APNs pushes on top.
    var jobsTracker = JobActivityTracker()
    /// Every job tracked by the single aggregate Live Activity: those still
    /// running plus recently finished ones, in start order.
    var trackedJobs: [JobContent] { jobsTracker.trackedJobs }
    /// Session ids currently streaming — the live job count for the widget.
    var streamingSessionIDs: Set<String> { jobsTracker.streamingSessionIDs }
    /// `true` once a foregrounded device reported it started the activity
    /// locally; suppresses the push-to-start until the activity goes away.
    var jobsActivityLocallyStarted = false
    /// Signature of the content-state last pushed, so an update only fires on
    /// a real change rather than on every session event.
    var lastPushedJobsSignature = ""
    /// Pending deferred push-to-start. The push-to-start is delayed briefly so
    /// a foregrounded device can start the activity locally instead; this task
    /// is cancelled once a device reports it did.
    var pendingStartTask: Task<Void, Never>?
    /// Minimum spacing between aggregate Live Activity update pushes. Coalesces
    /// bursts of job/todo events so APNs's scarce Live Activity budget isn't
    /// exhausted — otherwise the terminal "done" push gets dropped and the
    /// activity stalls on "running".
    static let jobsPushInterval: TimeInterval = 5
    /// When the last aggregate update push actually went out.
    var lastJobsPushDate: Date?
    /// Pending trailing push that flushes coalesced changes at the end of the
    /// throttle window; cancelled if the activity goes away first.
    var pendingJobsPushTask: Task<Void, Never>?
    /// Last widget job count pushed, so a widget push only fires on a change.
    var lastWidgetJobCount: Int = -1

    init() {
        // Persisted relay URL or sensible default for self-host.
        let stored = UserDefaults.standard.string(forKey: "mobileSync.relayURL")
        let initial = URL(string: stored ?? "ws://localhost:8787") ?? URL(string: "ws://localhost:8787")!
        self.relayURL = initial
        if AppSupport.isTestProcess {
            self.identity = DeviceIdentity(privateKey: Curve25519.KeyAgreement.PrivateKey())
        } else {
            do {
                if AppSupport.isReminderRecording {
                    self.identity = try DeviceIdentity.loadOrCreate(service: "app.rxlab.flowcy.code.recording.deviceKey")
                } else {
                    self.identity = try DeviceIdentity.loadOrCreate()
                }
            } catch {
                Self.logFatalKeychain(error)
                fatalError("Failed to load device identity: \(error)")
            }
        }
        self.client = SyncClient(identity: identity, relayURL: initial, directPathsEnabled: Self.directPathsEnabledSetting)
        loadPairedDevices()
        loadSavedRelayServers()
    }

    static func logFatalKeychain(_ error: Error) {
        Logger(subsystem: "com.idealapp.RxCode", category: "MobileSync")
            .fault("device-identity load failed: \(String(describing: error))")
    }

    // MARK: - Public API

    var localPublicKeyHex: String { identity.publicKeyHex }
    var localDeviceName: String { Host.current().localizedName ?? "Mac" }

    /// Begin (or resume) the relay connection. Safe to call multiple times.
    func start() {
        observePowerAndWake()
        Task { @MainActor in
            // Start all enabled relay servers
            for server in savedRelayServers where server.isEnabled {
                await startRelayServer(server)
            }

            // If no saved servers, we have nothing to connect to
            if savedRelayServers.isEmpty {
                logger.info("[MobileSync] no relay servers configured — waiting for user to add one")
            }
        }
        startPresenceProbeLoop()
    }

    private func observePowerAndWake() {
        guard wakeObservation == nil else { return }

        // Ignore presence, token and RTT updates. Only pairing and relay
        // configuration affect whether a phone can initiate a connection.
        let pairedURLs = $pairedDevices.map { devices in
            Set(devices.compactMap(\.relayURL).map { Self.normalize($0) })
        }.removeDuplicates()
        let enabledURLs = $savedRelayServers.map { servers in
            Set(servers.filter(\.isEnabled).map { Self.normalize($0.url) })
        }.removeDuplicates()
        powerObservation = Publishers.CombineLatest3($awakeMode, pairedURLs, enabledURLs)
            .sink { [power] mode, paired, enabled in
                power.update(mode: mode, hasPairedRelay: !paired.isDisjoint(with: enabled))
            }

        wakeObservation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.power.refresh()
                for server in self.savedRelayServers where server.isEnabled {
                    guard let client = self.additionalClients[server.id] else { continue }
                    Task { await client.recoverAfterWake() }
                }
            }
    }

    /// Start connection to a specific relay server.
    func startRelayServer(_ server: SavedRelayServer) async {
        guard let url = URL(string: server.url) else {
            logger.error("[MobileSync] invalid relay URL for server=\(server.name, privacy: .public)")
            return
        }

        // Check if already connected
        if additionalClients[server.id] != nil {
            logger.info("[MobileSync] relay already started server=\(server.name, privacy: .public)")
            return
        }

        logger.info("[MobileSync] starting relay server=\(server.name, privacy: .public) url=\(server.url, privacy: .public) desktopKey=\(String(self.identity.publicKeyHex.prefix(12)), privacy: .public)")

        let newClient = SyncClient(identity: identity, relayURL: url, directPathsEnabled: Self.directPathsEnabledSetting)
        additionalClients[server.id] = newClient

        // Add all paired devices that use this relay
        for device in pairedDevices where Self.normalize(device.relayURL ?? "") == Self.normalize(server.url) {
            do {
                try await newClient.addPeer(device.pubkeyHex)
                logger.info("[MobileSync] added paired peer mobileKey=\(String(device.pubkeyHex.prefix(12)), privacy: .public) to relay=\(server.name, privacy: .public)")
            } catch {
                logger.error("[MobileSync] failed to add paired peer mobileKey=\(String(device.pubkeyHex.prefix(12)), privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        // Subscribe to events
        let events = await newClient.events()
        additionalEventTasks[server.id]?.cancel()
        additionalEventTasks[server.id] = Task { @MainActor [weak self] in
            for await event in events {
                self?.handle(event: event, forServer: server)
            }
        }

        await newClient.start()
    }

    /// Stop connection to a specific relay server.
    func stopRelayServer(_ server: SavedRelayServer) async {
        additionalEventTasks[server.id]?.cancel()
        additionalEventTasks.removeValue(forKey: server.id)

        if let client = additionalClients.removeValue(forKey: server.id) {
            await client.stop()
            logger.info("[MobileSync] stopped relay server=\(server.name, privacy: .public)")
        }

        relayConnectionStates.removeValue(forKey: server.id)
        // The event task was cancelled before the client stopped, so its final
        // "back to relay" path reports never arrive. Clear the badges here.
        let serverURL = Self.normalize(server.url)
        for idx in pairedDevices.indices
        where Self.normalize(pairedDevices[idx].relayURL ?? "") == serverURL && pairedDevices[idx].activePath != .relay {
            pairedDevices[idx].activePath = .relay
            pairedDevices[idx].directRTTMillis = nil
        }
    }

    /// Normalize a URL string for comparison.
    static func normalize(_ urlString: String) -> String {
        urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Find the SyncClient that handles a device based on its relay URL.
    func clientForDevice(_ device: PairedDevice) -> SyncClient? {
        guard let deviceRelayURL = device.relayURL else { return nil }
        let normalizedDeviceURL = Self.normalize(deviceRelayURL)
        for server in savedRelayServers {
            if Self.normalize(server.url) == normalizedDeviceURL {
                return additionalClients[server.id]
            }
        }
        return nil
    }

    /// Find the SyncClient that should be used for a paired mobile key.
    ///
    /// Multirelay connections keep one client per relay server. Replies must
    /// go back through the relay used by the paired device, not the legacy
    /// single-relay client, otherwise request/response flows time out.
    func clientForPeer(_ pubkeyHex: String) -> SyncClient {
        guard let device = pairedDevices.first(where: { $0.pubkeyHex == pubkeyHex }),
              let deviceClient = clientForDevice(device)
        else {
            return client
        }
        return deviceClient
    }

    func stop() {
        stopBrowserFeeds()
        wakeObservation = nil
        powerObservation = nil
        power.update(mode: .never, hasPairedRelay: false)
        eventTask?.cancel()
        eventTask = nil
        pendingJobsPushTask?.cancel()
        pendingJobsPushTask = nil
        presenceProbeTask?.cancel()
        presenceProbeTask = nil

        // Stop all relay server connections
        for (serverID, task) in additionalEventTasks {
            task.cancel()
            additionalEventTasks.removeValue(forKey: serverID)
        }
        Task {
            for (serverID, client) in additionalClients {
                await client.stop()
                additionalClients.removeValue(forKey: serverID)
            }
        }
        relayConnectionStates.removeAll()
    }

    /// User preference for peer-to-peer direct paths. Defaults to on.
    static var directPathsEnabledSetting: Bool {
        if UserDefaults.standard.object(forKey: "mobileSync.directPathsEnabled") == nil { return true }
        return UserDefaults.standard.bool(forKey: "mobileSync.directPathsEnabled")
    }

    /// Toggle peer-to-peer direct paths, persist the choice, and rebuild every
    /// per-relay client (the ones that actually route paired devices) so the new
    /// setting takes effect immediately. Each rebuild re-adds the relay's peers
    /// and restarts its event task via `startRelayServer`.
    func setDirectPathsEnabled(_ enabled: Bool) {
        guard enabled != Self.directPathsEnabledSetting else { return }
        UserDefaults.standard.set(enabled, forKey: "mobileSync.directPathsEnabled")
        logger.info("[MobileSync] direct paths \(enabled ? "enabled" : "disabled", privacy: .public) — rebuilding relay clients")
        let servers = savedRelayServers.filter { $0.isEnabled }
        Task { @MainActor in
            for server in servers {
                await stopRelayServer(server)
                await startRelayServer(server)
            }
        }
    }

    /// Update the configured relay URL, persist it, and reconnect.
    func updateRelay(url: URL) {
        guard url != relayURL else { return }
        logger.info("[MobileSync] relay URL changed from \(self.relayURL.absoluteString, privacy: .public) to \(url.absoluteString, privacy: .public)")
        UserDefaults.standard.set(url.absoluteString, forKey: "mobileSync.relayURL")
        relayURL = url
        eventTask?.cancel()
        eventTask = nil
        let oldClient = client
        client = SyncClient(identity: identity, relayURL: url, directPathsEnabled: Self.directPathsEnabledSetting)
        connectionState = .disconnected
        Task { await oldClient.stop() }
        start()
    }

    // MARK: - Pairing

    /// Generate a fresh pairing token + show it as QR. Token expires in 2 min.
    /// - Parameter server: The relay server to pair through. If nil, uses the first enabled server.
    func beginPairing(viaServer server: SavedRelayServer? = nil) -> PairingToken? {
        let targetServer = server ?? savedRelayServers.first(where: { $0.isEnabled })
        guard let targetServer else {
            logger.warning("[Pairing] no relay server available for pairing")
            return nil
        }

        pairingRelayServerID = targetServer.id
        let token = PairingToken(
            relayURL: targetServer.url,
            desktopPubkeyHex: identity.publicKeyHex,
            oneTimeSecretHex: PairingToken.makeOneTimeSecret(),
            expiresAt: Date.now.addingTimeInterval(120),
            desktopName: localDeviceName
        )
        pairingToken = token
        isPairing = true
        pendingPairing = nil
        return token
    }

    /// Wait until a mobile finishes the pairing handshake. Returns when the
    /// user has either approved or cancelled the pending request.
    func awaitPairing() async -> PairingOutcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<PairingOutcome, Never>) in
            pairingContinuation = continuation
        }
    }

    /// Accept the pending pair request shown to the user in the pairing sheet.
    func acceptPendingPairing() async throws {
        guard let pending = pendingPairing, let id = pairingRelayServerID,
              let pairingClient = additionalClients[id], relayConnectionStates[id] == .connected,
              let relayURLString = pairingToken?.relayURL else { throw URLError(.notConnectedToInternet) }

        try await pairingClient.addPeer(pending.mobilePubkeyHex)
        let ack = PairAckPayload(accepted: true, desktopName: localDeviceName)
        try await pairingClient.send(.pairAck(ack), toHex: pending.mobilePubkeyHex)

        var device = PairedDevice(
            pubkeyHex: pending.mobilePubkeyHex,
            displayName: pending.displayName,
            platform: pending.platform,
            pushProvider: nil,
            pushToken: nil,
            apnsToken: nil,
            apnsEnvironment: Self.normalizedAPNSEnvironment(pending.apnsEnvironment),
            pairedAt: .now,
            lastSeen: .now,
            relayURL: relayURLString
        )
        // The mobile just completed a live pairing handshake — it is online.
        device.onlineState = .online
        device.lastOnlineTransitionAt = .now
        stopBrowserFeed(for: device.pubkeyHex)
        pairedDevices.removeAll { $0.pubkeyHex == device.pubkeyHex }
        pairedDevices.append(device)
        savePairedDevices()

        isPairing = false
        pendingPairing = nil
        pairingToken = nil
        pairingRelayServerID = nil
        pairingContinuation?.resume(returning: .accepted(device))
        pairingContinuation = nil
        logger.info("[Pairing] accepted mobile=\(pending.displayName, privacy: .public) mobileKey=\(String(pending.mobilePubkeyHex.prefix(12)), privacy: .public) relay=\(relayURLString, privacy: .public)")
    }

    func cancelPairing() {
        if let pending = pendingPairing, let id = pairingRelayServerID, let pairingClient = additionalClients[id] {
            Task {
                let ack = PairAckPayload(accepted: false, desktopName: localDeviceName, reason: "rejected")
                try? await pairingClient.addPeer(pending.mobilePubkeyHex)
                try? await pairingClient.send(.pairAck(ack), toHex: pending.mobilePubkeyHex)
                if !isPairedPeer(pending.mobilePubkeyHex) {
                    await pairingClient.removePeer(pending.mobilePubkeyHex)
                }
            }
        }
        isPairing = false
        pendingPairing = nil
        pairingToken = nil
        pairingRelayServerID = nil
        pairingContinuation?.resume(returning: .cancelled)
        pairingContinuation = nil
    }

    /// Remove a paired device and notify it before forgetting its pubkey.
    func unpair(_ device: PairedDevice) async {
        voiceCalls.removeEndpoint(device.pubkeyHex)
        let pubkeyHex = device.pubkeyHex

        // Optimistically remove from UI first for immediate feedback
        stopBrowserFeed(for: pubkeyHex)
        pairedDevices.removeAll { $0.pubkeyHex == pubkeyHex }
        savePairedDevices()
        clearSyncState(for: pubkeyHex)

        // Notify mobile and clean up peer connection (best-effort, ignore failures)
        if let deviceClient = clientForDevice(device) {
            try? await deviceClient.send(.unpair(UnpairPayload(reason: "desktop")), toHex: pubkeyHex)
            await deviceClient.removePeer(pubkeyHex)
        }
    }

    /// Rename a paired device locally.
    func renameDevice(_ device: PairedDevice, to newName: String) {
        guard let index = pairedDevices.firstIndex(where: { $0.pubkeyHex == device.pubkeyHex }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pairedDevices[index].displayName = trimmed
        savePairedDevices()
        logger.info("[MobileSync] renamed device mobileKey=\(String(device.pubkeyHex.prefix(12)), privacy: .public) newName=\(trimmed, privacy: .public)")
    }

    // MARK: - Notification fan-out

    /// Broadcast a message to all paired mobile peers that are not known to be
    /// offline. Peers in `.unknown` state are still attempted (default-open) so
    /// the very first send after launch isn't suppressed. Peers in `.offline`
    /// are skipped on the relay socket; APNs fan-out runs separately and is
    /// not gated here.
    ///
    /// Fan-out is parallel: each peer's socket write is awaited concurrently
    /// so a slow remote-relay RTT for one peer does not stall delivery to the
    /// others. The previous serial loop made a 5-peer broadcast cost roughly
    /// 5× the slowest relay RTT.
    var agentHubSyncSeq = UInt64(Date().timeIntervalSince1970 * 1000)
    var agentPayloadHandler: ((RxCodeSync.Payload, String) async -> Void)?

    private func broadcastToAllClients(_ payload: RxCodeSync.Payload) async {
        let targets: [(pubkeyHex: String, client: SyncClient)] = pairedDevices
            .filter { $0.onlineState != .offline }
            .map { ($0.pubkeyHex, clientForPeer($0.pubkeyHex)) }
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for target in targets {
                let peer = target.pubkeyHex
                if readingPeers.contains(peer) {
                    switch payload {
                    case .taskBoardUpdate:
                        // The task view fetches its visible boards when it returns.
                        continue
                    case .runTaskUpdate:
                        deferredWorkspaces.insert(peer)
                        continue
                    case .sessionUpdate(let update) where update.sessionID != subscribedSessions[peer]
                            && update.previousSessionID == nil && update.summary?.attention == nil:
                        if update.summary != nil { deferredWorkspaces.insert(peer) }
                        continue
                    default: break
                    }
                }
                if case .sessionUpdate(let update) = payload, compactPeers.contains(target.pubkeyHex) {
                    if let old = update.previousSessionID, subscribedSessions[target.pubkeyHex] == old {
                        subscribedSessions[target.pubkeyHex] = update.sessionID
                    }
                    guard update.shouldDeliver(to: subscribedSessions[target.pubkeyHex]) else { continue }
                }
                group.addTask {
                    try? await self.sendMeasured(payload, toHex: target.pubkeyHex, via: target.client)
                }
            }
        }
    }

    /// Send a notification to every paired device.
    ///
    /// Two delivery paths run for each broadcast:
    /// - the live WebSocket relay channel reaches devices that are currently
    ///   connected and foregrounded;
    /// - a best-effort APNs push reaches devices that are backgrounded or
    ///   offline, so a finished thread still surfaces a banner.
    func broadcastNotification(_ payload: NotificationPayload) {
        Task { await deliverNotification(payload) }
    }

    func deliverNotification(_ payload: NotificationPayload, shouldDeliver: @MainActor () -> Bool = { true }) async {
        guard shouldDeliver() else { return }
        await broadcastToAllClients(.notification(payload))
        guard shouldDeliver() else { return }
        await fanoutPush(payload)
    }

    // MARK: - Streaming hooks

    /// Called by AppState's streaming loop after each StreamEvent is folded
    /// into local state.
    func broadcastSessionUpdate(
        sessionID: String,
        kind: SessionUpdatePayload.Kind,
        message: ChatMessage?,
        isStreaming: Bool?,
        isThinking: Bool? = nil,
        summary: RxCodeSync.SessionSummary? = nil,
        previousSessionID: String? = nil,
        fileEditsChanged: Bool? = nil,
        agentRelayRevision: UInt64? = nil
    ) {
        Task {
            let payload = SessionUpdatePayload(
                sessionID: sessionID,
                kind: kind,
                message: message,
                isStreaming: isStreaming,
                isThinking: isThinking,
                summary: summary,
                previousSessionID: previousSessionID,
                fileEditsChanged: fileEditsChanged,
                agentRelayRevision: agentRelayRevision
            )
            await broadcastToAllClients(.sessionUpdate(payload))
        }
        updateJobTracking(
            sessionID: sessionID,
            kind: kind,
            isStreaming: isStreaming,
            summary: summary,
            previousSessionID: previousSessionID
        )
    }

    /// Mirror the desktop's current `AskUserQuestion` queue to every paired
    /// device. Sent whenever a question is queued or resolved so mobile can
    /// surface the same queue banner + question sheet.
    func broadcastQuestionQueue(_ questions: [PendingQuestionPayload]) {
        Task {
            await broadcastToAllClients(.questionQueue(QuestionQueuePayload(questions: questions)))
        }
    }

    /// Mirror the desktop's confirmations and relayed plans to every paired device.
    func broadcastConfirmationQueue(_ queue: ConfirmationQueuePayload) {
        Task {
            await broadcastToAllClients(.confirmationQueue(queue))
        }
    }

    func broadcastRunTaskUpdate(_ task: MobileRunTaskSnapshot) {
        Task {
            await broadcastToAllClients(.runTaskUpdate(RunTaskUpdatePayload(task: task)))
        }
    }

    func broadcastTaskBoardUpdate(_ snapshot: MobileTaskBoardSnapshot) {
        Task {
            await broadcastToAllClients(.taskBoardUpdate(TaskBoardUpdatePayload(snapshot: snapshot)))
        }
    }

    // MARK: - Online presence

    /// Mark a paired peer as online. Returns true if this changed the state
    /// (so callers can suppress per-event logging on repeats). Unknown peers
    /// are ignored.
    @discardableResult
    func markPeerOnline(_ pubkeyHex: String) -> Bool {
        guard let idx = pairedDevices.firstIndex(where: { $0.pubkeyHex == pubkeyHex }) else {
            return false
        }
        if pairedDevices[idx].onlineState == .online { return false }
        pairedDevices[idx].onlineState = .online
        pairedDevices[idx].lastOnlineTransitionAt = .now
        return true
    }

    /// Mark a paired peer as offline. Returns true if this changed the state
    /// (so the caller can warn once on the online → offline transition and
    /// stay quiet on repeats).
    @discardableResult
    func markPeerOffline(_ pubkeyHex: String) -> Bool {
        guard let idx = pairedDevices.firstIndex(where: { $0.pubkeyHex == pubkeyHex }) else {
            return false
        }
        if pairedDevices[idx].onlineState == .offline { return false }
        lastHubByPeer[pubkeyHex] = nil
        pairedDevices[idx].onlineState = .offline
        pairedDevices[idx].lastOnlineTransitionAt = .now
        return true
    }

    private func startPresenceProbeLoop() {
        presenceProbeTask?.cancel()
        presenceProbeTask = Task { @MainActor [weak self] in
            let interval = UInt64(Self.presenceProbeInterval * 1_000_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { return }
                await self?.probeOfflinePeers()
            }
        }
    }

    /// Send a `ping` to every peer currently marked offline. If the peer is
    /// in fact reachable it will reply with `pong`, the inbound path flips
    /// `onlineState` back to `.online`, and the next broadcast goes through.
    /// If the peer is still offline the relay returns `delivery_failed` and
    /// we stay quietly offline (no warning, since the transition already
    /// fired).
    func probeOfflinePeers() async {
        let targets = pairedDevices.filter { $0.onlineState == .offline }
        for device in targets {
            let target = clientForPeer(device.pubkeyHex)
            try? await target.send(.ping(PingPayload()), toHex: device.pubkeyHex)
        }
    }

    // MARK: - Persistence

    var pairedDevicesURL: URL {
        AppSupport.bundleScopedURL.appendingPathComponent("paired_devices.json")
    }

    func loadPairedDevices() {
        guard let data = try? Data(contentsOf: pairedDevicesURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        pairedDevices = (try? decoder.decode([PairedDevice].self, from: data)) ?? []
    }

    func savePairedDevices() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        do {
            let data = try encoder.encode(pairedDevices)
            try data.write(to: pairedDevicesURL, options: .atomic)
        } catch {
            logger.error("save paired_devices.json: \(error.localizedDescription)")
        }
    }

    // MARK: - Saved Relay Servers

    private static let savedRelayServersKey = "mobileSync.savedRelayServers"

    func loadSavedRelayServers() {
        guard let data = UserDefaults.standard.data(forKey: Self.savedRelayServersKey) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        savedRelayServers = (try? decoder.decode([SavedRelayServer].self, from: data)) ?? []
    }

    func saveSavedRelayServers() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(savedRelayServers)
            UserDefaults.standard.set(data, forKey: Self.savedRelayServersKey)
        } catch {
            logger.error("save relay servers: \(error.localizedDescription)")
        }
    }

    func addRelayServer(_ server: SavedRelayServer) {
        // Avoid duplicates by URL
        let normalizedURL = server.url.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if savedRelayServers.contains(where: {
            $0.url.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) == normalizedURL
        }) {
            return
        }
        savedRelayServers.append(server)
        saveSavedRelayServers()
        logger.info("[MobileSync] added relay server name=\(server.name, privacy: .public) url=\(server.url, privacy: .public)")
    }

    func removeRelayServer(_ server: SavedRelayServer) {
        savedRelayServers.removeAll { $0.id == server.id }
        saveSavedRelayServers()
        logger.info("[MobileSync] removed relay server name=\(server.name, privacy: .public)")
    }

    func updateRelayServer(_ server: SavedRelayServer) {
        guard let index = savedRelayServers.firstIndex(where: { $0.id == server.id }) else { return }
        savedRelayServers[index] = server
        saveSavedRelayServers()
    }
}

extension Notification.Name {
    static let mobileSyncSnapshotRequested = Notification.Name("mobileSync.snapshotRequested")
    static let mobileSyncUserMessageReceived = Notification.Name("mobileSync.userMessageReceived")
    static let mobileSyncCancelStreamRequested = Notification.Name("mobileSync.cancelStreamRequested")
    static let mobileSyncRemoveQueuedRequested = Notification.Name("mobileSync.removeQueuedRequested")
    static let mobileSyncNewSessionRequested = Notification.Name("mobileSync.newSessionRequested")
    static let mobileSyncThreadActionRequested = Notification.Name("mobileSync.threadActionRequested")
    static let mobileSyncLoadMoreMessagesRequested = Notification.Name("mobileSync.loadMoreMessagesRequested")
    static let mobileSyncSearchRequested = Notification.Name("mobileSync.searchRequested")
    static let mobileSyncThreadChangesRequested = Notification.Name("mobileSync.threadChangesRequested")
    static let mobileSyncRemoteFileRequested = Notification.Name("mobileSync.remoteFileRequested")
    static let mobileSyncBriefingContentRequested = Notification.Name("mobileSync.briefingContentRequested")
    static let mobileSyncSettingsUpdateReceived = Notification.Name("mobileSync.settingsUpdateReceived")
    static let mobileSyncPermissionResponse = Notification.Name("mobileSync.permissionResponse")
    static let mobileSyncQuestionAnswerReceived = Notification.Name("mobileSync.questionAnswerReceived")
    static let mobileSyncPlanDecisionReceived = Notification.Name("mobileSync.planDecisionReceived")
    static let mobileSyncConfirmationDecisionReceived = Notification.Name("mobileSync.confirmationDecisionReceived")
    static let mobileSyncBranchOpRequested = Notification.Name("mobileSync.branchOpRequested")
    static let mobileSyncFolderTreeRequested = Notification.Name("mobileSync.folderTreeRequested")
    static let mobileSyncCreateProjectRequested = Notification.Name("mobileSync.createProjectRequested")
    static let mobileSyncDeleteProjectRequested = Notification.Name("mobileSync.deleteProjectRequested")
    static let mobileSyncRunProfileMutationRequested = Notification.Name("mobileSync.runProfileMutationRequested")
    static let mobileSyncRunProfileRunRequested = Notification.Name("mobileSync.runProfileRunRequested")
    static let mobileSyncRunProfileStopRequested = Notification.Name("mobileSync.runProfileStopRequested")
    static let mobileSyncRunnableDetectRequested = Notification.Name("mobileSync.runnableDetectRequested")
    static let mobileSyncSkillCatalogRequested = Notification.Name("mobileSync.skillCatalogRequested")
    static let mobileSyncSkillMutationRequested = Notification.Name("mobileSync.skillMutationRequested")
    static let mobileSyncSkillSourceMutationRequested = Notification.Name("mobileSync.skillSourceMutationRequested")
    static let mobileSyncACPRegistryRequested = Notification.Name("mobileSync.acpRegistryRequested")
    static let mobileSyncACPMutationRequested = Notification.Name("mobileSync.acpMutationRequested")
    static let mobileSyncMCPConfigRequested = Notification.Name("mobileSync.mcpConfigRequested")
    static let mobileSyncMCPMutationRequested = Notification.Name("mobileSync.mcpMutationRequested")
    static let mobileSyncAutopilotRequested = Notification.Name("mobileSync.autopilotRequested")
    static let mobileSyncTaskBoardRequested = Notification.Name("mobileSync.taskBoardRequested")
}
