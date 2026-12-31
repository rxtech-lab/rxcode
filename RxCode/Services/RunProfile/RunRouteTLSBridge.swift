import Foundation
import NIOCore
import NIOPosix
import Network
import Security
import os

/// Terminates TLS 1.2/1.3 per SNI hostname using Apple's Network.framework and
/// forwards decrypted HTTP/1.1 / WebSocket streams to an internal loopback NIO
/// listener authenticated with an ephemeral per-instance secret.
actor RunRouteTLSBridge {
    typealias InstallHTTP = @Sendable (Channel, String, String) throws -> Void

    private struct CachedListener {
        let listener: NWListener
        let port: Int
        var lastUsed: ContinuousClock.Instant
    }

    private let authority: RunRouteTLSAuthority
    private let loop: EventLoop
    private let installHTTP: InstallHTTP
    private let queue = DispatchQueue(label: "app.rxlab.flowcy.run-route-tls", qos: .userInitiated, attributes: .concurrent)
    private let secret: Data
    private let peerIPs = OSAllocatedUnfairLock<[UInt16: String]>(initialState: [:])
    private let activeConnections = OSAllocatedUnfairLock<[UUID: BridgedPair]>(initialState: [:])

    private var internalListener: Channel?
    private var internalPort: Int?
    private var tlsListeners: [String: CachedListener] = [:]
    private var pendingListeners: [String: Task<Int, Error>] = [:]
    private var isShutDown = false
    private let maxCachedListeners = 32

    init(
        authority: RunRouteTLSAuthority,
        loop: EventLoop,
        installHTTP: @escaping InstallHTTP
    ) {
        self.authority = authority
        self.loop = loop
        self.installHTTP = installHTTP
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        self.secret = Data(bytes)
    }

    nonisolated func registerPeerIP(localPort: UInt16, clientIP: String) {
        peerIPs.withLock { $0[localPort] = clientIP }
    }

    nonisolated func clearPeerIP(localPort: UInt16) {
        _ = peerIPs.withLock { $0.removeValue(forKey: localPort) }
    }

    private nonisolated func takePeerIP(localPort: UInt16) -> String? {
        peerIPs.withLock { $0.removeValue(forKey: localPort) }
    }

    func tlsPort(for hostname: String) async throws -> Int {
        guard !isShutDown else { throw CancellationError() }
        let normalized = hostname.lowercased()
        guard RunProxyRequest.isValidLocalhostHostname(normalized) else {
            throw RunRouteTLSError.invalidHostname(hostname)
        }
        if var existing = tlsListeners[normalized] {
            existing.lastUsed = .now
            tlsListeners[normalized] = existing
            return existing.port
        }
        if let pending = pendingListeners[normalized] {
            return try await pending.value
        }

        let task = Task<Int, Error> {
            let plaintextPort = try await ensureInternalListener()
            let identity = try await authority.identity(for: normalized)
            return try await startTLSListener(
                hostname: normalized,
                identity: identity,
                plaintextPort: plaintextPort
            )
        }
        pendingListeners[normalized] = task
        defer { pendingListeners.removeValue(forKey: normalized) }
        return try await task.value
    }

    func shutdown() async {
        isShutDown = true
        for task in pendingListeners.values { task.cancel() }
        pendingListeners.removeAll()
        for entry in tlsListeners.values { entry.listener.cancel() }
        tlsListeners.removeAll()
        let pairs = activeConnections.withLock { map -> [BridgedPair] in
            let all = Array(map.values)
            map.removeAll()
            return all
        }
        for pair in pairs { pair.teardown() }
        peerIPs.withLock { $0.removeAll() }
        if let listener = internalListener {
            internalListener = nil
            internalPort = nil
            try? await listener.close()
        }
    }

    private func ensureInternalListener() async throws -> Int {
        if let internalPort { return internalPort }
        let secret = self.secret
        let installHTTP = self.installHTTP
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let listener = try await ServerBootstrap(group: loop)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.autoRead, value: false)
            .childChannelOption(.maxMessagesPerRead, value: 1)
            .childChannelOption(.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        RunProxyInternalPreambleHandler(secret: secret, installHTTP: installHTTP)
                    )
                }
            }
            .bind(to: address).get()
        guard let boundPort = listener.localAddress?.port else {
            try? await listener.close()
            throw POSIXError(.EADDRNOTAVAIL)
        }
        internalListener = listener
        internalPort = boundPort
        return boundPort
    }

    private func startTLSListener(
        hostname: String,
        identity: LocalTLSIdentity,
        plaintextPort: Int
    ) async throws -> Int {
        guard !isShutDown else { throw CancellationError() }

        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_local_identity(secOptions, identity.secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(secOptions, "http/1.1")

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let listener = try NWListener(using: parameters)
        let bridge = self
        let secret = self.secret
        let queue = self.queue

        listener.newConnectionHandler = { tlsConnection in
            bridge.handleAcceptedTLS(
                tlsConnection,
                hostname: hostname,
                plaintextPort: plaintextPort,
                secret: secret,
                queue: queue
            )
        }

        let boundPort: Int = try await withCheckedThrowingContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard settled.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    if let raw = listener.port?.rawValue {
                        continuation.resume(returning: Int(raw))
                    } else {
                        listener.cancel()
                        continuation.resume(throwing: POSIXError(.EADDRNOTAVAIL))
                    }
                case .failed(let error):
                    guard settled.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    listener.cancel()
                    continuation.resume(throwing: error)
                case .cancelled:
                    guard settled.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        if isShutDown {
            listener.cancel()
            throw CancellationError()
        }

        if tlsListeners.count >= maxCachedListeners,
           let oldest = tlsListeners.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            tlsListeners.removeValue(forKey: oldest)?.listener.cancel()
        }
        tlsListeners[hostname] = CachedListener(listener: listener, port: boundPort, lastUsed: .now)
        return boundPort
    }

    private nonisolated func handleAcceptedTLS(
        _ tlsConnection: NWConnection,
        hostname: String,
        plaintextPort: Int,
        secret: Data,
        queue: DispatchQueue
    ) {
        let pairID = UUID()
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let internalConnection = NWConnection(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: UInt16(plaintextPort))!,
            using: NWParameters(tls: nil, tcp: tcpOptions)
        )
        let pair = BridgedPair(tls: tlsConnection, internalConn: internalConnection) { [activeConnections] in
            _ = activeConnections.withLock { $0.removeValue(forKey: pairID) }
        }
        activeConnections.withLock { $0[pairID] = pair }

        let startedForwarding = OSAllocatedUnfairLock(initialState: false)

        tlsConnection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard startedForwarding.withLock({ let was = $0; $0 = true; return !was }) else { return }
                let peerIP: String
                if case .hostPort(_, let remotePort) = tlsConnection.endpoint {
                    peerIP = self?.takePeerIP(localPort: remotePort.rawValue) ?? "127.0.0.1"
                } else {
                    peerIP = "127.0.0.1"
                }
                let preamble = Self.encodePreamble(secret: secret, clientIP: peerIP, sni: hostname)
                internalConnection.stateUpdateHandler = { internalState in
                    switch internalState {
                    case .ready:
                        internalConnection.send(content: preamble, completion: .contentProcessed { error in
                            if error != nil {
                                pair.teardown()
                                return
                            }
                            pair.startPumping()
                        })
                    case .failed, .cancelled:
                        pair.teardown()
                    default:
                        break
                    }
                }
                internalConnection.start(queue: queue)
            case .failed, .cancelled:
                pair.teardown()
            default:
                break
            }
        }
        tlsConnection.start(queue: queue)
    }

    private nonisolated static func encodePreamble(secret: Data, clientIP: String, sni: String) -> Data {
        let ipBytes = Data(clientIP.utf8)
        let sniBytes = Data(sni.utf8)
        var data = Data(capacity: 16 + 2 + ipBytes.count + 2 + sniBytes.count)
        data.append(secret)
        data.append(UInt8((ipBytes.count >> 8) & 0xFF))
        data.append(UInt8(ipBytes.count & 0xFF))
        data.append(ipBytes)
        data.append(UInt8((sniBytes.count >> 8) & 0xFF))
        data.append(UInt8(sniBytes.count & 0xFF))
        data.append(sniBytes)
        return data
    }
}

private nonisolated final class BridgedPair: Sendable {
    private let tls: NWConnection
    private let internalConn: NWConnection
    private let closed = OSAllocatedUnfairLock(initialState: false)
    private let onTeardown: @Sendable () -> Void

    init(tls: NWConnection, internalConn: NWConnection, onTeardown: @escaping @Sendable () -> Void) {
        self.tls = tls
        self.internalConn = internalConn
        self.onTeardown = onTeardown
    }

    func startPumping() {
        pump(from: tls, to: internalConn)
        pump(from: internalConn, to: tls)
    }

    private func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { sendError in
                    if sendError != nil {
                        self.teardown()
                    } else if isComplete || error != nil {
                        destination.send(
                            content: nil,
                            contentContext: .finalMessage,
                            isComplete: true,
                            completion: .contentProcessed { _ in self.teardown() }
                        )
                    } else {
                        self.pump(from: source, to: destination)
                    }
                })
            } else if isComplete || error != nil {
                destination.send(
                    content: nil,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { _ in self.teardown() }
                )
            } else {
                self.pump(from: source, to: destination)
            }
        }
    }

    func teardown() {
        let shouldClose = closed.withLock { was in
            if was { return false }
            was = true
            return true
        }
        guard shouldClose else { return }
        tls.cancel()
        internalConn.cancel()
        onTeardown()
    }
}

/// Validates the 16-byte per-process token and extracts original client IP and
/// SNI hostname on the internal plaintext loopback listener before installing
/// the standard HTTP pipeline.
private nonisolated final class RunProxyInternalPreambleHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let secret: Data
    private let installHTTP: RunRouteTLSBridge.InstallHTTP
    private var buffer = ByteBuffer()
    private var installed = false

    init(secret: Data, installHTTP: @escaping RunRouteTLSBridge.InstallHTTP) {
        self.secret = secret
        self.installHTTP = installHTTP
    }

    func channelActive(context: ChannelHandlerContext) {
        context.channel.read()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var chunk = unwrapInboundIn(data)
        if installed {
            context.fireChannelRead(wrapInboundOut(chunk))
            return
        }
        buffer.writeBuffer(&chunk)
        guard buffer.readableBytes >= 18 else {
            context.channel.read()
            return
        }
        let base = buffer.readerIndex
        guard let ipLen = buffer.getInteger(at: base + 16, as: UInt16.self), ipLen <= 64 else {
            context.close(promise: nil)
            return
        }
        let sniLenOffset = base + 18 + Int(ipLen)
        guard buffer.readableBytes >= 20 + Int(ipLen) else {
            context.channel.read()
            return
        }
        guard let sniLen = buffer.getInteger(at: sniLenOffset, as: UInt16.self), sniLen <= 256 else {
            context.close(promise: nil)
            return
        }
        let totalPreamble = 20 + Int(ipLen) + Int(sniLen)
        guard buffer.readableBytes >= totalPreamble else {
            context.channel.read()
            return
        }
        guard let receivedSecret = buffer.readBytes(length: 16),
              Self.constantTimeEqual(receivedSecret, secret),
              buffer.readInteger(as: UInt16.self) != nil,
              let ip = buffer.readString(length: Int(ipLen)),
              buffer.readInteger(as: UInt16.self) != nil,
              let sni = buffer.readString(length: Int(sniLen))
        else {
            context.close(promise: nil)
            return
        }

        installed = true
        do {
            try installHTTP(context.channel, ip, sni)
        } catch {
            context.close(promise: nil)
            return
        }
        let remaining = buffer.readableBytes > 0 ? buffer : nil
        buffer = ByteBuffer()
        if let remaining {
            context.fireChannelRead(wrapInboundOut(remaining))
            context.fireChannelReadComplete()
        } else {
            context.channel.read()
        }
        context.pipeline.removeHandler(context: context, promise: nil)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if installed { context.fireChannelReadComplete() }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private static func constantTimeEqual(_ lhs: [UInt8], _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= a ^ b }
        return diff == 0
    }
}
