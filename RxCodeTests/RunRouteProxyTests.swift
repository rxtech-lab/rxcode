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
        let proxy = RunRouteProxy { name in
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
