import Foundation
import XCTest
import os
@testable import RxCode

final class RunRouteProxyTests: XCTestCase, @unchecked Sendable {
    func testRoutingIsolationStreamingAndDisconnect() async throws {
        // A separate HTTP stack exercises real socket framing, including bytes
        // that arrive together with the 101 response and a streamed upload.
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        fixture.arguments = ["-u", "-c", Self.fixture]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        fixture.standardInput = input
        fixture.standardOutput = output
        fixture.standardError = errors
        try fixture.run()
        defer { if fixture.isRunning { fixture.terminate() } }

        // Python's unbuffered print can split one line across several pipe writes.
        func readSignal() throws -> String {
            var line = Data()
            while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
                if byte.first == 0x0A { break }
                line.append(byte)
            }
            return String(decoding: line, as: UTF8.self)
        }
        let message = try readSignal()
        let ports = message.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard ports.count == 2 else {
            XCTFail("Fixture failed to bind loopback")
            return
        }
        let port = ports[0], servicePort = ports[1]
        let generation = UUID(), execution = UUID(), otherGeneration = UUID()
        let rejected = OSAllocatedUnfairLock(initialState: Set<UUID>())
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let authorityDir = FileManager.default.temporaryDirectory.appendingPathComponent("rxcode-tls-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: authorityDir) }
        let authority = RunRouteTLSAuthority(directory: authorityDir)
        let proxy = RunRouteProxy(tlsAuthority: authority) { name in
            switch name {
            case "stopped.localhost": return .inactive
            case "web.localhost", "rewrite.localhost", "other.localhost": break
            case "stale.localhost":
                let count = checks.withLock { $0 += 1; return $0 }
                if count > 1 { return .inactive }
            default: return .unknown
            }
            return .active(RunDestination(host: "127.0.0.1", port: servicePort, executionID: execution,
                                          generation: name == "other.localhost" ? otherGeneration : generation,
                                          rewriteHost: name == "rewrite.localhost"))
        } rejectedHost: { id in
            rejected.withLock { _ = $0.insert(id) }
        }

        try await proxy.start(port: port)
        try input.fileHandleForWriting.write(contentsOf: Data("start\n".utf8))
        let state = try readSignal()
        if state == "disconnect" { await proxy.disconnect(generation: generation) }
        fixture.waitUntilExit()
        await proxy.shutdown()
        let diagnostics = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(fixture.terminationStatus, 0, diagnostics)
        XCTAssertEqual(state, "disconnect", diagnostics)
        XCTAssertEqual(rejected.withLock { $0 }, [execution])
        XCTAssertEqual(checks.withLock { $0 }, 2)
    }

    func testHTTPSRoutingSNIIsolationWebSocketAndDisconnect() async throws {
        let authorityDir = FileManager.default.temporaryDirectory.appendingPathComponent("rxcode-https-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: authorityDir) }
        let authority = RunRouteTLSAuthority(directory: authorityDir)
        let caFile = try await authority.ensureCACertificateFile()

        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        fixture.arguments = ["-u", "-c", Self.httpsFixture, caFile.path]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        fixture.standardInput = input
        fixture.standardOutput = output
        fixture.standardError = errors
        try fixture.run()
        defer { if fixture.isRunning { fixture.terminate() } }

        func readSignal() throws -> String {
            var line = Data()
            while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
                if byte.first == 0x0A { break }
                line.append(byte)
            }
            return String(decoding: line, as: UTF8.self)
        }
        let message = try readSignal()
        let ports = message.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard ports.count == 2 else {
            XCTFail("HTTPS fixture failed to bind loopback")
            return
        }
        let port = ports[0], servicePort = ports[1]
        let generation = UUID(), execution = UUID(), otherGeneration = UUID()
        let proxy = RunRouteProxy(tlsAuthority: authority) { name in
            switch name {
            case "stopped.localhost": return .inactive
            case "web.localhost", "other.localhost": break
            default: return .unknown
            }
            return .active(RunDestination(
                host: "127.0.0.1",
                port: servicePort,
                executionID: execution,
                generation: name == "other.localhost" ? otherGeneration : generation,
                rewriteHost: false
            ))
        } rejectedHost: { _ in }

        try await proxy.start(port: port)
        try input.fileHandleForWriting.write(contentsOf: Data("start\n".utf8))
        let state = try readSignal()
        if state == "disconnect" { await proxy.disconnect(generation: generation) }
        fixture.waitUntilExit()
        await proxy.shutdown()
        let diagnostics = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(fixture.terminationStatus, 0, diagnostics)
        XCTAssertEqual(state, "disconnect", diagnostics)
    }

    func testTLSAuthorityAndClientHelloSNIParser() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rxcode-ca-unit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let authority = RunRouteTLSAuthority(directory: dir)
        let firstCA = try await authority.caCertificateDER()
        let leafA = try await authority.identity(for: "web.localhost")
        let leafB = try await authority.identity(for: "web.localhost")
        XCTAssertEqual(leafA.leafDER, leafB.leafDER, "Repeated requests for the same hostname should reuse the cached leaf cert")
        let spki = await authority.chromeSPKIList()
        XCTAssertEqual(spki.count, 2)
        XCTAssertTrue(spki.allSatisfy { Data(base64Encoded: $0)?.count == 32 })

        // Re-instantiating from the same directory reloads the persisted CA.
        let reloaded = RunRouteTLSAuthority(directory: dir)
        let secondCA = try await reloaded.caCertificateDER()
        XCTAssertEqual(firstCA, secondCA)

        do {
            _ = try await authority.identity(for: "example.com")
            XCTFail("Expected invalid hostname error")
        } catch {}

        // Build a minimal valid TLS ClientHello with SNI "app-1234.localhost".
        let host = Array("app-1234.localhost".utf8)
        let sniEntry: [UInt8] = [0x00, UInt8(host.count >> 8), UInt8(host.count & 0xFF)] + host
        let sniList: [UInt8] = [UInt8(sniEntry.count >> 8), UInt8(sniEntry.count & 0xFF)] + sniEntry
        let sniExt: [UInt8] = [0x00, 0x00, UInt8(sniList.count >> 8), UInt8(sniList.count & 0xFF)] + sniList
        let extensions: [UInt8] = [UInt8(sniExt.count >> 8), UInt8(sniExt.count & 0xFF)] + sniExt
        var body: [UInt8] = [0x03, 0x03] + [UInt8](repeating: 0xAA, count: 32)
        body += [0x00] // session_id len
        body += [0x00, 0x02, 0x13, 0x01] // cipher suites
        body += [0x01, 0x00] // compression
        body += extensions
        let hsHeader: [UInt8] = [0x01, UInt8((body.count >> 16) & 0xFF), UInt8((body.count >> 8) & 0xFF), UInt8(body.count & 0xFF)]
        let recordLen = hsHeader.count + body.count
        let record: [UInt8] = [0x16, 0x03, 0x01, UInt8(recordLen >> 8), UInt8(recordLen & 0xFF)] + hsHeader + body

        XCTAssertEqual(TLSClientHelloParser.parse(Array(record.prefix(4))), .incomplete)
        XCTAssertEqual(TLSClientHelloParser.parse(Array(record.prefix(10))), .incomplete)
        XCTAssertEqual(TLSClientHelloParser.parse(record), .serverName("app-1234.localhost"))
        XCTAssertEqual(TLSClientHelloParser.parse(Array("GET / HTTP/1.1\r\n\r\n".utf8)), .invalid)
    }

    private static let httpsFixture = #"""
    import http.client, http.server, signal, socket, ssl, sys, threading
    signal.alarm(25)
    socket.setdefaulttimeout(5)
    ca_file = sys.argv[1]
    stream_cancelled = threading.Event()
    class Service(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, *args): pass
        def reply(self, body, status=200):
            self.send_response(status)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        def do_GET(self):
            if self.path == '/reload':
                self.connection.sendall((
                    'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'
                    'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n').encode() + b'\x81\x02hi')
                self.connection.sendall(self.rfile.read(8))
                self.connection.recv(1)
                self.close_connection = True
            elif self.path in ('/stream', '/cancel'):
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.end_headers()
                self.wfile.write(b'data: hello\n\n')
                if self.connection.recv(1) == b'' and self.path == '/cancel':
                    stream_cancelled.set()
            else:
                fields = [self.headers['Host'], self.headers['X-Forwarded-For'],
                          self.headers['X-Forwarded-Proto'], self.headers['Forwarded']]
                self.reply('|'.join(fields).encode())
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Service)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as candidate:
        candidate.bind(('127.0.0.1', 0))
        port = candidate.getsockname()[1]
    print(port, server.server_port)
    assert input() == 'start'

    ctx = ssl.create_default_context(cafile=ca_file)
    ctx.check_hostname = True
    ctx.verify_mode = ssl.CERT_REQUIRED

    web = f'web.localhost:{port}'
    other = f'other.localhost:{port}'

    def tls_client(sni, ip='127.0.0.1'):
        raw = socket.create_connection((ip, port), timeout=5)
        return ctx.wrap_socket(raw, server_hostname=sni)

    def response(s):
        r = http.client.HTTPResponse(s)
        r.begin()
        return r

    def get(s, host, path='/'):
        s.sendall(f'GET {path} HTTP/1.1\r\nHost: {host}\r\n\r\n'.encode())
        return response(s)

    # 1. Both plain HTTP and HTTPS work on the exact same port.
    with socket.create_connection(('127.0.0.1', port), timeout=5) as plain:
        r = get(plain, web)
        assert r.status == 200
        assert r.read() == f'{web}|127.0.0.1|http|for=127.0.0.1;host="{web}";proto=http'.encode()

    with tls_client('web.localhost') as s:
        r = get(s, web)
        assert r.status == 200
        assert r.read() == f'{web}|127.0.0.1|https|for=127.0.0.1;host="{web}";proto=https'.encode()

    # 2. IPv6 client IP is preserved over HTTPS.
    with tls_client('web.localhost', ip='::1') as s:
        r = get(s, web)
        assert r.status == 200
        assert r.read() == f'{web}|::1|https|for="[::1]";host="{web}";proto=https'.encode()

    # 3. Domain fronting (SNI != Host) is rejected with 421.
    with tls_client('web.localhost') as s:
        r = get(s, other)
        assert r.status == 421

    # 4. Inactive route over HTTPS returns 503 with no-store.
    with tls_client('stopped.localhost') as s:
        r = get(s, f'stopped.localhost:{port}')
        assert r.status == 503 and r.getheader('Cache-Control') == 'no-store'

    # 5. Closing an HTTPS SSE stream cancels the upstream promptly.
    with tls_client('web.localhost') as s:
        with get(s, web, '/cancel') as stream:
            assert stream.read(13) == b'data: hello\n\n'
    assert stream_cancelled.wait(3), 'Closed HTTPS SSE client left upstream connected'

    # 6. WebSocket (wss://) upgrade and bidirectional frames + generation disconnect.
    ws = tls_client('web.localhost')
    ws.sendall((f'GET /reload HTTP/1.1\r\nHost: {web}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'
                'Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n').encode())
    reader = ws.makefile('rb')
    assert b'101' in reader.readline()
    while reader.readline() != b'\r\n': pass
    assert reader.read(4) == b'\x81\x02hi'
    frame = b'\x81\x82abcdef'
    ws.sendall(frame)
    assert reader.read(8) == frame

    peer = tls_client('other.localhost')
    assert get(peer, other).status == 200
    peer.close()
    peer = tls_client('other.localhost')
    assert get(peer, other).read().startswith(other.encode())

    print('disconnect')
    assert ws.recv(1) == b''
    assert get(peer, other).read().startswith(other.encode())
    peer.close()
    ws.close()
    """#

    private static let fixture = #"""
    import http.client, http.server, signal, socket, threading
    signal.alarm(25)
    socket.setdefaulttimeout(4)
    stream_cancelled = threading.Event()
    upgrade_started = threading.Event()
    upgrade_cancelled = threading.Event()
    class Service(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, *args): pass
        def reply(self, body, status=200):
            self.send_response(status)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        def do_GET(self):
            if self.path in ('/reload', '/bad'):
                accept = 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=' if self.path == '/reload' else 'invalid'
                self.connection.sendall((
                    'HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'
                    'Sec-WebSocket-Accept: ' + accept + '\r\n\r\n').encode() + b'\x81\x02hi')
                self.connection.sendall(self.rfile.read(8))
                self.connection.recv(1)
                self.close_connection = True
            elif self.path == '/stall':
                upgrade_started.set()
                if self.connection.recv(1) == b'':
                    upgrade_cancelled.set()
            elif self.path in ('/stream', '/cancel'):
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.end_headers()
                self.wfile.write(b'data: hello\n\n')
                if self.connection.recv(1) == b'' and self.path == '/cancel':
                    stream_cancelled.set()
            elif self.path == '/restricted' and not self.headers['Host'].startswith('localhost:'):
                self.reply(b'Blocked request. This host is not allowed.', 403)
            else:
                self.reply(self.headers['Host'].encode())
        def do_POST(self):
            if self.path == '/chunks':
                assert self.headers.get('Transfer-Encoding') == 'chunked'
                chunks = []
                while True:
                    count = int(self.rfile.readline(), 16)
                    chunk = self.rfile.read(count)
                    assert self.rfile.readline() == b'\r\n'
                    if not count: break
                    chunks.append(chunk)
                    if len(chunks) == 1:
                        self.connection.sendall(b'HTTP/1.1 103 Early Hints\r\n\r\n')
                self.reply(b''.join(chunks))
                return
            body = self.rfile.read(int(self.headers['Content-Length']))
            fields = [self.path, self.headers['Host'], self.headers['X-Forwarded-For'],
                      self.headers['X-Forwarded-Host'], self.headers['X-Forwarded-Proto'],
                      self.headers['Forwarded'], str(self.headers.get('X-Forwarded-Spoof'))]
            self.reply('|'.join(fields).encode() + body)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Service)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as candidate:
        candidate.bind(('127.0.0.1', 0))
        port = candidate.getsockname()[1]
    print(port, server.server_port)
    assert input() == 'start'
    web = f'web.localhost:{port}'
    rewrite = f'rewrite.localhost:{port}'
    direct = f'localhost:{server.server_port}'
    def client(ip='127.0.0.1'):
        return socket.create_connection((ip, port), timeout=4)
    def response(s):
        r = http.client.HTTPResponse(s)
        r.begin()
        return r
    def get(s, host, path='/', extra=''):
        s.sendall(f'GET {path} HTTP/1.1\r\nHost: {host}\r\n{extra}\r\n'.encode())
        return response(s)
    for host in ('unknown.localhost:'+str(port), '127.0.0.1:'+str(port), 'web.localhost:0',
                 web + '\r\nHost: ' + rewrite, web + ', ' + rewrite, web+'@elsewhere', ''):
        with client() as s:
            assert get(s, host).status == 421, host
    for start in ('CONNECT 127.0.0.1:22', 'GET http://other.localhost/', 'GET //other.localhost'):
        with client() as s:
            s.sendall(f'{start} HTTP/1.1\r\nHost: {web}\r\n\r\n'.encode())
            assert response(s).status == 421
    with client('::1') as s:
        r = get(s, f'stopped.localhost:{port}', extra='Accept: text/html\r\n')
        assert r.status == 503 and r.getheader('Cache-Control') == 'no-store' and b'refresh' in r.read()
    with client() as s:
        assert get(s, f'stale.localhost:{port}').status == 503
    for header in ('Connection: Host', 'Connection: content-length', 'Upgrade: anything'):
        with client() as s:
            assert get(s, web, extra=header+'\r\n').status == 421
    with client() as s:
        assert get(s, web).read() == web.encode()
        assert get(s, rewrite, '/restricted').read() == direct.encode()
        r = get(s, web, '/restricted'); assert r.status == 403 and r.read()
        assert get(s, 'unknown.localhost:'+str(port)).status == 421
    with client() as s:
        # Pipelined requests arriving in one socket read still need separate lookups.
        s.sendall((f'GET / HTTP/1.1\r\nHost: {web}\r\n\r\n'
                   f'GET / HTTP/1.1\r\nHost: unknown.localhost:{port}\r\n\r\n').encode())
        results = s.makefile('rb').read()
        assert results.startswith(b'HTTP/1.1 200 ') and web.encode() + b'HTTP/1.1 421 ' in results, results
    with client() as s:
        with get(s, web, '/cancel') as stream:
            assert stream.read(13) == b'data: hello\n\n'
    assert stream_cancelled.wait(2), 'A closed browser left the idle SSE upstream connected'
    with client() as s:
        # Wait for proof of delivery of the first bytes before finishing the upload.
        s.sendall((f'POST /chunks HTTP/1.1\r\nHost: {web}\r\nTransfer-Encoding: chunked\r\n\r\n'
                   '3\r\nabc\r\n').encode())
        assert response(s).status == 103
        s.sendall(b'3\r\ndef\r\n0\r\n\r\n')
        assert response(s).read() == b'abcdef'
    with client() as s:
        payload = bytes(range(256))*2048
        s.sendall((f'POST /p?q=a%20b HTTP/1.1\r\nHost: {web}\r\nContent-Length: {len(payload)}\r\n'
                   'Forwarded: spoof\r\nX-Forwarded-For: spoof\r\nX-Forwarded-Host: spoof\r\n'
                   'X-Forwarded-Spoof: yes\r\n\r\n').encode() + payload)
        expected = f'/p?q=a%20b|{web}|127.0.0.1|{web}|http|for=127.0.0.1;host="{web}";proto=http|None'
        assert response(s).read() == expected.encode() + payload
    def upgrade(s, path):
        s.sendall((f'GET {path} HTTP/1.1\r\nHost: {web}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'
                   'Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n').encode())
    with client() as s:
        upgrade(s, '/stall')
        assert upgrade_started.wait(2), 'WebSocket request did not reach the service'
    assert upgrade_cancelled.wait(2), 'A closed browser left a pending WebSocket upgrade connected'
    with client() as s:
        upgrade(s, '/bad')
        assert response(s).status == 502
    ws, events, idle = client(), client(), client()
    upgrade(ws, '/reload')
    reader = ws.makefile('rb')
    assert b'101' in reader.readline()
    while reader.readline() != b'\r\n': pass
    assert reader.read(4) == b'\x81\x02hi'
    frame = b'\x81\x82abcdef'
    ws.sendall(frame)
    assert reader.read(8) == frame
    stream = get(events, web, '/stream')
    assert stream.read(13) == b'data: hello\n\n'
    assert get(idle, web).read() == web.encode()
    peer = client()
    other = f'other.localhost:{port}'
    assert get(peer, other).read() == other.encode()
    print('disconnect')
    for s in (ws, events, idle):
        assert s.recv(1) == b''
    assert get(peer, other).read() == other.encode()
    """#
}
