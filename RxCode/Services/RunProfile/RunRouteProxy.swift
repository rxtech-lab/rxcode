import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// Desktop-only. Both listeners and both ends of every connection use one event
/// loop. Lookups may suspend for process inspection without blocking that loop.
actor RunRouteProxy {
    typealias Lookup = @Sendable (String) async -> RunRouteLookup
    typealias HostRejection = @Sendable (UUID) -> Void

    private let clients: RunProxyClients
    private var binding: Task<[Channel], Error>?
    private var listeningPort: Int?

    init(lookup: @escaping Lookup, rejectedHost: @escaping HostRejection) {
        clients = RunProxyClients(lookup: lookup, rejectedHost: rejectedHost)
    }

    func start(port: Int) async throws {
        if let binding {
            guard listeningPort == port else { throw POSIXError(.EADDRINUSE) }
            _ = try await binding.value
            return
        }
        guard (1...65535).contains(port) else { throw POSIXError(.EINVAL) }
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
                            .childChannelInitializer { client in clients.install(on: client, port: port) }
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
                await clients.close()
                throw error
            }
        }
        listeningPort = port
        binding = task
        do {
            _ = try await task.value
        } catch {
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

    init(lookup: @escaping RunRouteProxy.Lookup, rejectedHost: @escaping RunRouteProxy.HostRejection) {
        self.lookup = lookup
        self.rejectedHost = rejectedHost
    }

    func install(on client: Channel, port: Int) -> EventLoopFuture<Void> {
        loop.makeCompletedFuture {
            let pipeline = client.pipeline.syncOperations
            var configuration = HTTPResponseEncoder.Configuration()
            // HEAD and responses delimited by EOF require different framing.
            configuration.automaticallySetFramingHeaders = false
            try pipeline.addHandler(HTTPResponseEncoder(configuration: configuration), name: "encoder")
            try pipeline.addHandler(
                ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)), name: "decoder"
            )
            try pipeline.addHandler(NIOHTTPResponseHeadersValidator(), name: "validator")
            let session = RunProxySession(client: client, port: port, lookup: self.lookup, rejectedHost: self.rejectedHost)
            try pipeline.addHandler(session)
            let id = ObjectIdentifier(client)
            self.sessions[id] = session
            client.closeFuture.whenComplete { _ in self.sessions.removeValue(forKey: id) }
        }
    }

    func close(generation: UUID? = nil) async {
        try? await loop.submit {
            for session in self.sessions.values where generation == nil || generation == session.generation {
                session.close()
            }
        }.get()
    }
}
