import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// One downstream connection. A fresh upstream is opened for each request,
/// including pipelined requests on an existing keep-alive connection. The two
/// handlers and every future callback run on the downstream event loop.
nonisolated final class RunProxySession: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart

    private let client: Channel
    private let port: Int
    private let scheme: RunProxyScheme
    private let clientIPOverride: String?
    private let tlsServerName: String?
    private let lookup: RunRouteProxy.Lookup
    private let rejectedHost: RunRouteProxy.HostRejection

    private var destination: RunDestination?
    var generation: UUID? { destination?.generation }
    private var upstream: Channel?
    private var request: RunProxyRequest?
    private var pending = CircularBuffer<HTTPServerRequestPart>()
    private var connected = false
    private var sentEnd = false
    private var responseStarted = false
    private var hostErrorSample: String?
    private var readingDuringUpgrade = false
    private var switching = false
    fileprivate var upgraded = false
    private var closing = false

    init(client: Channel, port: Int, scheme: RunProxyScheme = .http,
         clientIP: String? = nil, tlsServerName: String? = nil,
         lookup: @escaping RunRouteProxy.Lookup,
         rejectedHost: @escaping RunRouteProxy.HostRejection) {
        self.client = client
        self.port = port
        self.scheme = scheme
        self.clientIPOverride = clientIP
        self.tlsServerName = tlsServerName
        self.lookup = lookup
        self.rejectedHost = rejectedHost
    }

    func channelActive(context: ChannelHandlerContext) { client.read() }
    func channelInactive(context: ChannelHandlerContext) { close() }
    func errorCaught(context: ChannelHandlerContext, error: Error) { close() }

    func close() {
        closing = true
        upstream?.close(promise: nil)
        client.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !closing else { return }
        if upgraded {
            upstream?.pipeline.syncOperations.writeAndFlush(data, promise: nil)
        } else {
            pending.append(unwrapInboundIn(data))
            drain()
        }
    }

    // Auto-read is off on both channels. At most one socket read is buffered
    // while establishing a connection or waiting for a previous response.
    func channelReadComplete(context: ChannelHandlerContext) { readClient() }
    func channelWritabilityChanged(context: ChannelHandlerContext) { readUpstream() }

    fileprivate func readClient() {
        guard !closing, !switching, pending.isEmpty else { return }
        // Keep one read outstanding during long responses so an idle SSE stream
        // sees the browser disconnect. A queued request pauses reads again.
        guard request == nil || (connected && upstream?.isWritable == true) else { return }
        if sentEnd && !upgraded && request?.expectedAccept != nil {
            // Watch for EOF while waiting for 101. The HTTP decoder buffers any
            // early frames until removal, so allow only one extra socket read.
            guard !readingDuringUpgrade else { return }
            readingDuringUpgrade = true
        }
        client.read()
    }

    fileprivate func readUpstream() {
        if !closing && !switching && connected && client.isWritable { upstream?.read() }
    }

    private func drain() {
        while !pending.isEmpty && !closing {
            if request == nil {
                guard case .head(let head) = pending.removeFirst(),
                      let next = RunProxyRequest(head, port: port, scheme: scheme, tlsServerName: tlsServerName)
                else { return fail(.misdirectedRequest) }
                request = next
                destination = nil
                resolve(next)
                return
            }
            guard connected, !sentEnd, let upstream else { return }
            switch pending.removeFirst() {
            case .head:
                return close()
            case .body(let buffer):
                upstream.writeAndFlush(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
            case .end:
                sentEnd = true
                upstream.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
            }
        }
    }

    private func resolve(_ next: RunProxyRequest) {
        client.eventLoop.makeFutureWithTask { [lookup] in await lookup(next.host) }.whenSuccess { result in
            guard !self.closing else { return }
            switch result {
            case .unknown: self.fail(.misdirectedRequest)
            case .inactive: self.fail(.serviceUnavailable)
            case .active(let target): self.connect(to: target, for: next)
            }
        }
    }

    private func connect(to target: RunDestination, for next: RunProxyRequest) {
        guard ["127.0.0.1", "::1"].contains(target.host),
              (1...65535).contains(target.port), target.port != port,
              let address = try? SocketAddress(ipAddress: target.host, port: target.port)
        else { return fail(.badGateway) }
        destination = target
        ClientBootstrap(group: client.eventLoop)
            .connectTimeout(.seconds(3))
            .channelOption(.autoRead, value: false)
            .channelOption(.maxMessagesPerRead, value: 1)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    var config = HTTPRequestEncoder.Configuration()
                    config.automaticallySetFramingHeaders = false
                    try pipeline.addHandler(HTTPRequestEncoder(configuration: config), name: "encoder")
                    let decoder = HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes,
                                                      informationalResponseStrategy: .forward)
                    try pipeline.addHandler(ByteToMessageHandler(decoder), name: "decoder")
                    try pipeline.addHandler(NIOHTTPRequestHeadersValidator(), name: "validator")
                    try pipeline.addHandler(RunProxyUpstream(self))
                }
            }
            .connect(to: address).whenComplete { result in
                switch result {
                case .failure: self.upstreamFailed()
                case .success(let channel):
                    guard !self.closing else { return channel.close(promise: nil) }
                    self.upstream = channel
                    // Recheck ownership and the route generation after TCP connect,
                    // before disclosing any request bytes to a potentially reused port.
                    channel.eventLoop.makeFutureWithTask { [lookup = self.lookup] in
                        await lookup(next.host)
                    }.whenSuccess { current in
                        guard !self.closing else { return }
                        guard case .active(target) = current else { return self.fail(.serviceUnavailable) }
                        self.connected = true
                        let peer = self.clientIPOverride ?? self.client.remoteAddress?.ipAddress ?? "127.0.0.1"
                        let head = next.forwarded(to: target, clientIP: peer)
                        channel.writeAndFlush(HTTPClientRequestPart.head(head), promise: nil)
                        self.drain()
                        self.readUpstream()
                        self.readClient()
                    }
                }
            }
    }

    fileprivate func upstreamFailed(_ channel: Channel? = nil) {
        guard !closing, channel == nil || channel === upstream else { return }
        if let host = request?.host {
            Task { [lookup] in _ = await lookup(host) }
        }
        fail(.badGateway)
    }

    fileprivate func receive(_ data: NIOAny, from channel: Channel) {
        guard channel === upstream, !closing, let request else { return }
        if upgraded {
            client.pipeline.syncOperations.writeAndFlush(data, promise: nil)
            return
        }
        switch RunProxyUpstream.unwrapInboundIn(data) {
        case .head(let source):
            guard let head = request.response(source) else { return fail(.badGateway) }
            switching = source.status == .switchingProtocols
            responseStarted = switching || source.status.code >= 200
            if (source.status == .badRequest || source.status == .forbidden), destination?.rewriteHost == false {
                hostErrorSample = ""
            }
            client.writeAndFlush(HTTPServerResponsePart.head(head), promise: nil)
        case .body(let body):
            if let sample = hostErrorSample {
                let prefix = body.readableBytesView.prefix(2048 - sample.utf8.count)
                let text = sample + String(decoding: prefix, as: UTF8.self).lowercased()
                if text.contains("host") && (text.contains("not allowed") || text.contains("invalid host")),
                   let destination {
                    rejectedHost(destination.executionID)
                    hostErrorSample = nil
                } else {
                    hostErrorSample = text.utf8.count < 2048 ? text : nil
                }
            }
            client.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(body)), promise: nil)
        case .end:
            let written = client.writeAndFlush(HTTPServerResponsePart.end(nil))
            if switching {
                // Do not remove a decoder in the middle of its own decode callback.
                client.eventLoop.execute { self.upgrade(channel) }
                return
            }
            upstream = nil
            channel.close(promise: nil)
            guard request.original.isKeepAlive, request.expectedAccept == nil, sentEnd else {
                closing = true
                written.whenComplete { _ in self.close() }
                return
            }
            self.request = nil
            connected = false
            sentEnd = false
            responseStarted = false
            hostErrorSample = nil
            drain()
            readClient()
        }
    }

    private func upgrade(_ channel: Channel) {
        guard !closing, sentEnd, pending.isEmpty else { return close() }
        upgraded = true
        // Remove both sets of outbound handlers first. A decoder may forward
        // the first WebSocket frame immediately when it is removed.
        for side in [channel, client] {
            side.pipeline.removeHandler(name: "validator", promise: nil)
            side.pipeline.removeHandler(name: "encoder", promise: nil)
        }
        for side in [channel, client] {
            side.pipeline.removeHandler(name: "decoder", promise: nil)
        }
        switching = false
        readClient()
        readUpstream()
    }

    private func fail(_ status: HTTPResponseStatus) {
        guard !closing else { return }
        guard !responseStarted else { return close() }
        closing = true
        upstream?.close(promise: nil)
        let retry = status == .serviceUnavailable && request?.original.method == .GET
            && request?.original.headers.first(name: "accept")?.contains("text/html") == true
        let message = retry
            ? """
            <!doctype html><meta charset="utf-8"><meta http-equiv="refresh" content="3">
            <title>Service inactive</title><style>body{font:16px system-ui;margin:10vw;color-scheme:light dark}</style>
            <h1>Service inactive</h1><p>Rerun this profile in RxCode. Retrying in 3 seconds…</p>
            """
            : status.reasonPhrase
        let headers = HTTPHeaders([
            ("Cache-Control", "no-store"), ("Connection", "close"),
            ("Content-Type", retry ? "text/html; charset=utf-8" : "text/plain"),
            ("Content-Length", String(message.utf8.count))
        ])
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        client.write(HTTPServerResponsePart.head(head), promise: nil)
        if request?.original.method != .HEAD {
            client.write(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(string: message))), promise: nil)
        }
        client.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in self.close() }
    }
}

private nonisolated final class RunProxyUpstream: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    private let session: RunProxySession

    init(_ session: RunProxySession) { self.session = session }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { session.receive(data, from: context.channel) }
    func channelReadComplete(context: ChannelHandlerContext) { session.readUpstream() }
    func channelWritabilityChanged(context: ChannelHandlerContext) { session.readClient() }
    func channelInactive(context: ChannelHandlerContext) { session.upstreamFailed(context.channel) }
    func errorCaught(context: ChannelHandlerContext, error: Error) { session.upstreamFailed(context.channel) }
}
