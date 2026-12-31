import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// Desktop-only. Both listeners and both ends of every connection use one event
/// loop. Lookups may suspend for process inspection without blocking that loop.
/// Each listener port transparently serves both HTTP and HTTPS by inspecting the
/// first byte of each TCP connection (`0x16` = TLS ClientHello).
actor RunRouteProxy {
    typealias Lookup = @Sendable (String) async -> RunRouteLookup
    typealias HostRejection = @Sendable (UUID) -> Void

    private let clients: RunProxyClients
    private let tlsAuthority: RunRouteTLSAuthority?
    private var tlsBridge: RunRouteTLSBridge?
    private var binding: Task<[Channel], Error>?
    private var listeningPort: Int?

    init(
        tlsAuthority: RunRouteTLSAuthority? = .shared,
        lookup: @escaping Lookup,
        rejectedHost: @escaping HostRejection
    ) {
        self.tlsAuthority = tlsAuthority
        clients = RunProxyClients(lookup: lookup, rejectedHost: rejectedHost)
    }

    func start(port: Int) async throws {
        if let binding {
            guard listeningPort == port else { throw POSIXError(.EADDRINUSE) }
            _ = try await binding.value
            return
        }
        guard (1...65535).contains(port) else { throw POSIXError(.EINVAL) }
        let bridge: RunRouteTLSBridge? = tlsAuthority.map { authority in
            RunRouteTLSBridge(authority: authority, loop: clients.loop) { [clients] channel, clientIP, sni in
                try clients.installHTTP(
                    on: channel,
                    port: port,
                    scheme: .https,
                    clientIP: clientIP,
                    tlsServerName: sni
                )
            }
        }
        tlsBridge = bridge
        let task = Task { [clients] in
            var listeners: [Channel] = []
            do {
                for host in ["127.0.0.1", "::1"] {
                    do {
                        let address = try SocketAddress(ipAddress: host, port: port)
                        let listener = try await ServerBootstrap(group: clients.loop)
                            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                            .childChannelOption(.autoRead, value: false)
                            .childChannelOption(.maxMessagesPerRead, value: 1)
                            .childChannelInitializer { client in
                                clients.install(on: client, port: port, tlsBridge: bridge)
                            }
                            .bind(to: address).get()
                        listeners.append(listener)
                    } catch let error as IOError where [EAFNOSUPPORT, EADDRNOTAVAIL].contains(error.errnoCode) {
                        continue
                    }
                }
                guard !listeners.isEmpty else { throw POSIXError(.EADDRNOTAVAIL) }
                return listeners
            } catch {
                for listener in listeners { try? await listener.close() }
                await bridge?.shutdown()
                await clients.close()
                throw error
            }
        }
        listeningPort = port
        binding = task
        do {
            _ = try await task.value
        } catch {
            await bridge?.shutdown()
            tlsBridge = nil
            binding = nil
            listeningPort = nil
            throw error
        }
    }

    func disconnect(generation: UUID) async {
        await clients.close(generation: generation)
    }

    func shutdown() async {
        if let listeners = try? await binding?.value {
            for listener in listeners { try? await listener.close() }
        }
        await tlsBridge?.shutdown()
        tlsBridge = nil
        await clients.close()
        binding = nil
        listeningPort = nil
    }
}

/// All mutations, including teardown, run exclusively on `loop`.
private nonisolated final class RunProxyClients: @unchecked Sendable {
    let loop = MultiThreadedEventLoopGroup.singleton.next()
    private let lookup: RunRouteProxy.Lookup
    private let rejectedHost: RunRouteProxy.HostRejection
    private var sessions: [ObjectIdentifier: RunProxySession] = [:]
    private var activeChannels: [ObjectIdentifier: Channel] = [:]

    init(lookup: @escaping RunRouteProxy.Lookup, rejectedHost: @escaping RunRouteProxy.HostRejection) {
        self.lookup = lookup
        self.rejectedHost = rejectedHost
    }

    func install(on client: Channel, port: Int, tlsBridge: RunRouteTLSBridge?) -> EventLoopFuture<Void> {
        loop.makeCompletedFuture {
            let id = ObjectIdentifier(client)
            self.activeChannels[id] = client
            client.closeFuture.whenComplete { _ in self.activeChannels.removeValue(forKey: id) }
            try client.pipeline.syncOperations.addHandler(
                RunProxyProtocolDetector(port: port, clients: self, tlsBridge: tlsBridge)
            )
        }
    }

    func installHTTP(
        on client: Channel,
        port: Int,
        scheme: RunProxyScheme,
        clientIP: String?,
        tlsServerName: String?
    ) throws {
        let pipeline = client.pipeline.syncOperations
        var configuration = HTTPResponseEncoder.Configuration()
        // HEAD and responses delimited by EOF require different framing.
        configuration.automaticallySetFramingHeaders = false
        try pipeline.addHandler(HTTPResponseEncoder(configuration: configuration), name: "encoder")
        try pipeline.addHandler(
            ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), name: "decoder"
        )
        try pipeline.addHandler(NIOHTTPResponseHeadersValidator(), name: "validator")
        let session = RunProxySession(
            client: client,
            port: port,
            scheme: scheme,
            clientIP: clientIP,
            tlsServerName: tlsServerName,
            lookup: self.lookup,
            rejectedHost: self.rejectedHost
        )
        try pipeline.addHandler(session)
        let id = ObjectIdentifier(client)
        self.sessions[id] = session
        client.closeFuture.whenComplete { _ in self.sessions.removeValue(forKey: id) }
    }

    func close(generation: UUID? = nil) async {
        try? await loop.submit {
            for session in self.sessions.values where generation == nil || generation == session.generation {
                session.close()
            }
            if generation == nil {
                for channel in self.activeChannels.values {
                    channel.close(promise: nil)
                }
            }
        }.get()
    }
}

/// Peeks the first byte of each accepted TCP connection. Plain HTTP proceeds
/// directly on this channel; TLS ClientHello (`0x16`) extracts SNI and tunnels
/// raw ciphertext to the per-SNI `RunRouteTLSBridge` listener.
private nonisolated final class RunProxyProtocolDetector: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private enum Mode {
        case detecting
        case httpPassthrough
        case connectingTLS
        case tunneling(Channel)
    }

    private let port: Int
    private let clients: RunProxyClients
    private let tlsBridge: RunRouteTLSBridge?
    private var mode: Mode = .detecting
    private var buffered = ByteBuffer()
    private var closing = false

    init(port: Int, clients: RunProxyClients, tlsBridge: RunRouteTLSBridge?) {
        self.port = port
        self.clients = clients
        self.tlsBridge = tlsBridge
    }

    func channelActive(context: ChannelHandlerContext) {
        context.channel.read()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !closing else { return }
        var chunk = unwrapInboundIn(data)
        switch mode {
        case .httpPassthrough:
            context.fireChannelRead(wrapInboundOut(chunk))
        case .tunneling(let backend):
            backend.writeAndFlush(chunk, promise: nil)
        case .connectingTLS:
            buffered.writeBuffer(&chunk)
        case .detecting:
            buffered.writeBuffer(&chunk)
            guard buffered.readableBytes > 0,
                  let firstByte = buffered.getInteger(at: buffered.readerIndex, as: UInt8.self)
            else { return }
            if firstByte != 0x16 {
                switchToHTTP(context: context)
            } else {
                handleTLSClientHello(context: context)
            }
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        switch mode {
        case .httpPassthrough:
            context.fireChannelReadComplete()
        case .tunneling(let backend):
            if !closing && backend.isWritable { context.channel.read() }
        case .detecting, .connectingTLS:
            break
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        switch mode {
        case .httpPassthrough:
            context.fireChannelWritabilityChanged()
        case .tunneling(let backend):
            if !closing && context.channel.isWritable { backend.read() }
        case .detecting, .connectingTLS:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        closing = true
        switch mode {
        case .httpPassthrough:
            context.fireChannelInactive()
        case .tunneling(let backend):
            backend.close(promise: nil)
        case .detecting, .connectingTLS:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        closing = true
        switch mode {
        case .httpPassthrough:
            context.fireErrorCaught(error)
        case .tunneling(let backend):
            backend.close(promise: nil)
            context.close(promise: nil)
        case .detecting, .connectingTLS:
            context.close(promise: nil)
        }
    }

    private func switchToHTTP(context: ChannelHandlerContext) {
        mode = .httpPassthrough
        do {
            try clients.installHTTP(
                on: context.channel,
                port: port,
                scheme: .http,
                clientIP: nil,
                tlsServerName: nil
            )
        } catch {
            closing = true
            context.close(promise: nil)
            return
        }
        let initial = buffered
        buffered = ByteBuffer()
        context.fireChannelRead(wrapInboundOut(initial))
        context.fireChannelReadComplete()
        context.pipeline.removeHandler(context: context, promise: nil)
    }

    private func handleTLSClientHello(context: ChannelHandlerContext) {
        guard let tlsBridge else {
            closing = true
            context.close(promise: nil)
            return
        }
        let bytes = Array(buffered.readableBytesView)
        switch TLSClientHelloParser.parse(bytes) {
        case .incomplete:
            if buffered.readableBytes > TLSClientHelloParser.maxRecordLength + 5 {
                closing = true
                context.close(promise: nil)
            } else {
                context.channel.read()
            }
        case .invalid:
            closing = true
            context.close(promise: nil)
        case .serverName(let sni):
            guard let sni, RunProxyRequest.isValidLocalhostHostname(sni) else {
                closing = true
                context.close(promise: nil)
                return
            }
            mode = .connectingTLS
            let client = context.channel
            let peerIP = client.remoteAddress?.ipAddress ?? "127.0.0.1"
            client.eventLoop.makeFutureWithTask {
                try await tlsBridge.tlsPort(for: sni)
            }.whenComplete { result in
                guard !self.closing else { return }
                switch result {
                case .failure:
                    self.closing = true
                    client.close(promise: nil)
                case .success(let tlsPort):
                    self.connectTLSBackend(client: client, tlsPort: tlsPort, peerIP: peerIP, tlsBridge: tlsBridge)
                }
            }
        }
    }

    private func connectTLSBackend(
        client: Channel,
        tlsPort: Int,
        peerIP: String,
        tlsBridge: RunRouteTLSBridge
    ) {
        guard let address = try? SocketAddress(ipAddress: "127.0.0.1", port: tlsPort) else {
            closing = true
            client.close(promise: nil)
            return
        }
        ClientBootstrap(group: client.eventLoop)
            .connectTimeout(.seconds(3))
            .channelOption(.autoRead, value: false)
            .channelOption(.maxMessagesPerRead, value: 1)
            .channelOption(.socketOption(.tcp_nodelay), value: 1)
            .channelInitializer { backend in
                backend.eventLoop.makeCompletedFuture {
                    try backend.pipeline.syncOperations.addHandler(RunProxyTLSBackendHandler(client: client))
                }
            }
            .connect(to: address).whenComplete { result in
                switch result {
                case .failure:
                    self.closing = true
                    client.close(promise: nil)
                case .success(let backend):
                    guard !self.closing,
                          let localPort = backend.localAddress?.port,
                          (1...65535).contains(localPort)
                    else {
                        backend.close(promise: nil)
                        client.close(promise: nil)
                        return
                    }
                    let portKey = UInt16(localPort)
                    tlsBridge.registerPeerIP(localPort: portKey, clientIP: peerIP)
                    backend.closeFuture.whenComplete { _ in
                        tlsBridge.clearPeerIP(localPort: portKey)
                        client.close(promise: nil)
                    }
                    self.mode = .tunneling(backend)
                    let initial = self.buffered
                    self.buffered = ByteBuffer()
                    backend.writeAndFlush(initial, promise: nil)
                    backend.read()
                    if backend.isWritable { client.read() }
                }
            }
    }
}

private nonisolated final class RunProxyTLSBackendHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let client: Channel

    init(client: Channel) {
        self.client = client
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        client.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if client.isWritable { context.channel.read() }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { client.read() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        client.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
        client.close(promise: nil)
    }
}
