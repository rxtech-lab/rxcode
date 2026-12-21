import Darwin
import Foundation
import XCTest
@testable import RxCode

@MainActor
final class RunServiceDetectorTests: XCTestCase {
    func testConcurrentReservationsAndReconciliation() async throws {
        let allocator = RunPortAllocator()
        let first = UUID()
        let second = UUID()
        async let a = allocator.reserve(preferred: 41113, excluding: [17890], executionID: first)
        async let b = allocator.reserve(preferred: 41113, excluding: [17890], executionID: second)
        let (portA, portB) = try await (a, b)
        XCTAssertNotEqual(portA, portB)
        let third = UUID()
        let other = try await allocator.reserve(preferred: 17890, excluding: [17890], executionID: third)
        XCTAssertNotEqual(other, 17890)
        await allocator.release(executionID: third)
        await allocator.reconcile(ports: [other], executionID: first)
        let reclaimed = try await allocator.reserve(preferred: portA, excluding: [], executionID: third)
        XCTAssertEqual(reclaimed, portA)
        let different = try await allocator.reserve(preferred: other, excluding: [], executionID: UUID())
        XCTAssertNotEqual(different, other)
        await allocator.release(executionID: first)
        let freed = try await allocator.reserve(preferred: other, excluding: [], executionID: UUID())
        XCTAssertEqual(freed, other)
    }

    func testIPv6LoopbackAndWildcardExcludePreferredPort() async throws {
        for addr in [in6addr_loopback, in6addr_any] {
            let socket = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
            guard socket >= 0 else { throw XCTSkip("IPv6 unavailable") }
            defer { close(socket) }
            var ipv6 = sockaddr_in6()
            var size = socklen_t(MemoryLayout<sockaddr_in6>.size)
            ipv6.sin6_len = UInt8(size)
            ipv6.sin6_family = sa_family_t(AF_INET6)
            ipv6.sin6_addr = addr
            let bound = withUnsafeMutablePointer(to: &ipv6) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(socket, $0, size) == 0 && getsockname(socket, $0, &size) == 0
                }
            }
            XCTAssertTrue(bound)
            XCTAssertEqual(listen(socket, 1), 0)
            let preferred = Int(ipv6.sin6_port.bigEndian)
            let actual = try await RunPortAllocator().reserve(preferred: preferred, excluding: [], executionID: UUID())
            XCTAssertNotEqual(actual, preferred)
        }
    }

    func testOrphanCleanupWhenWrapperExitsBeforeDiscovery() async throws {
        let output = Pipe()
        let input = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", """
        trap '' HUP
        /bin/sleep 15 </dev/null >/dev/null 2>&1 &
        print $!
        read answer
        """]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let detector = RunServiceDetector(wrapperPID: process.processIdentifier, executionID: UUID(), command: "",
                                          markerURL: FileManager.default.temporaryDirectory)
        try input.fileHandleForWriting.write(contentsOf: Data("exit\n".utf8))
        let data = try output.fileHandleForReading.readToEnd()
        let pid = try XCTUnwrap(data.flatMap { pid_t(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines)) })
        let orphan = try XCTUnwrap(RunProcess(pid))
        for _ in 0..<40 where process.isRunning { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(process.isRunning)
        await detector.terminate()
        XCTAssertFalse(orphan.isAlive)
    }

    func testCleanupOfChildSpawnedByTerminationHandler() async throws {
        let output = Pipe()
        let input = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-fc", """
        trap '' HUP
        on_stop() {
          /bin/sleep 10 </dev/null >/dev/null 2>&1 &
          print $!
          exit 0
        }
        trap on_stop TERM
        print ready
        read answer
        """]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let detector = RunServiceDetector(wrapperPID: process.processIdentifier, executionID: UUID(), command: "",
                                          markerURL: FileManager.default.temporaryDirectory)
        let reader = output.fileHandleForReading
        XCTAssertEqual(reader.availableData, Data("ready\n".utf8))
        await detector.terminate()
        let data = try reader.readToEnd()
        let pid = try XCTUnwrap(data.flatMap { pid_t(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines)) })
        XCTAssertNil(RunProcess(pid))
    }

    func testReusedSocketAndTransferredPortRevokeOwnershipBeforeNextDiscovery() async throws {
        // The main command first rebinds its own descriptor, then releases
        // the port to the wrapper outside the main process tree.
        let script = #"""
        import http.server, os, signal, subprocess, sys, threading
        signal.alarm(15)
        def serve(port):
            server = http.server.HTTPServer(('127.0.0.1', port), http.server.SimpleHTTPRequestHandler)
            threading.Thread(target=server.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True).start()
            return server
        if len(sys.argv) == 1:
            with open('pid', 'w') as marker:
                marker.write(str(os.getpid()))
            server = serve(0)
            port, fd = server.server_port, server.fileno()
            print(port, flush=True)
            input()
            server.shutdown()
            server.server_close()
            server = serve(port)
            assert server.fileno() == fd
            print('rebound', flush=True)
            input()
            server.shutdown()
            server.server_close()
            print('released', flush=True)
            input()
        else:
            main = subprocess.Popen([sys.executable, __file__], stdout=subprocess.PIPE, text=True)
            port = int(main.stdout.readline())
            print(port, flush=True)
            print(main.stdout.readline().strip(), flush=True)
            assert main.stdout.readline().strip() == 'released'
            server = serve(port)
            print('transferred', flush=True)
            signal.pause()
        """#
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try script.write(to: directory.appendingPathComponent("rebind.py"), atomically: true, encoding: .utf8)
        let input = Pipe(), output = Pipe()
        let wrapper = Process()
        wrapper.currentDirectoryURL = directory
        wrapper.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        wrapper.arguments = ["rebind.py", "wrapper"]
        wrapper.standardInput = input
        wrapper.standardOutput = output
        wrapper.standardError = FileHandle.nullDevice
        try wrapper.run()
        let detector = RunServiceDetector(wrapperPID: wrapper.processIdentifier, executionID: UUID(),
                                          command: "python3 rebind.py", markerURL: directory.appendingPathComponent("pid"))
        do {
            let reader = output.fileHandleForReading
            let message = String(decoding: reader.availableData, as: UTF8.self)
            let port = try XCTUnwrap(Int(message.trimmingCharacters(in: .newlines)))
            let hint = "http://127.0.0.1:\(port)"
            let first = await detector.discover(output: hint)
            let original = try XCTUnwrap(first.first)
            try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
            XCTAssertEqual(reader.availableData, Data("rebound\n".utf8))
            let stillOwnsOriginal = await detector.owns(original)
            XCTAssertFalse(stillOwnsOriginal)
            let second = await detector.discover(output: hint)
            let replacement = try XCTUnwrap(second.first)
            XCTAssertEqual(original.owner, replacement.owner)
            XCTAssertEqual(original.port, replacement.port)
            XCTAssertNotEqual(original, replacement)
            try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
            XCTAssertEqual(reader.availableData, Data("transferred\n".utf8))
            let stillOwnsReplacement = await detector.owns(replacement)
            XCTAssertFalse(stillOwnsReplacement)
            let final = await detector.discover(output: hint)
            XCTAssertTrue(final.isEmpty)
        } catch {
            await detector.terminate()
            throw error
        }
        await detector.terminate()
    }

    func testOwnedMainListenersExcludeDebugRawSetupAndUnrelatedEndpoints() async throws {
        // The server ignores the injected PORT and starts after a short delay.
        // One listener is a raw protocol. Redirecting HEADs must not be followed.
        let server = """
        import http.server, signal, socketserver, threading, time, socket
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_HEAD(self):
                self.send_response(self.server.code)
                if self.server.code == 302:
                    self.send_header('Location', 'http://127.0.0.1:1/unreachable')
                self.end_headers()
        class Raw(socketserver.BaseRequestHandler):
            def handle(self):
                self.request.recv(1024)
                self.request.sendall(b'non-http\\r\\n')
        class IPv6(http.server.HTTPServer):
            address_family = socket.AF_INET6
        def start(code, cls=http.server.HTTPServer, handler=Handler):
            host = '::1' if cls is IPv6 else '127.0.0.1'
            s = cls((host, 0), handler)
            s.code = code
            threading.Thread(target=s.serve_forever, daemon=True).start()
            return str(s.server_address[1])
        time.sleep(0.25)
        ports = [start(401), start(404, IPv6), start(302), start(500), start(0, socketserver.TCPServer, Raw)]
        with open('ports', 'w') as f:
            f.write(' '.join(ports))
        time.sleep(15)
        """
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try server.write(to: directory.appendingPathComponent("server.py"), atomically: true, encoding: .utf8)
        let id = UUID()
        let wrapper = Process()
        wrapper.currentDirectoryURL = directory
        wrapper.executableURL = URL(fileURLWithPath: "/bin/zsh")
        wrapper.arguments = ["-fc", """
        trap 'exit $?' EXIT
        /usr/bin/python3 -c 'import http.server,signal; signal.alarm(15); http.server.HTTPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler).serve_forever()' &
        (
          zmodload zsh/system
          print $sysparams[pid] > pid
          export RXCODE_EXECUTION_ID=\(id.uuidString)
          export PORT=1
          /usr/bin/python3 server.py
          exit $?
        )
        """]
        wrapper.standardOutput = FileHandle.nullDevice
        wrapper.standardError = FileHandle.nullDevice
        try wrapper.run()
        let detector = RunServiceDetector(wrapperPID: wrapper.processIdentifier, executionID: id,
                                          command: "python3 server.py", markerURL: directory.appendingPathComponent("pid"))
        do {
            let early = await detector.discover(output: "http://localhost:1")
            XCTAssertTrue(early.isEmpty)
            var ports: [Int] = []
            for _ in 0..<60 {
                let contents = try? String(contentsOf: directory.appendingPathComponent("ports"), encoding: .utf8)
                ports = contents?.split(separator: " ").compactMap { Int($0) } ?? []
                if ports.count == 5 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard ports.count == 5 else { throw POSIXError(.ETIMEDOUT) }
            let listeners = await detector.discover(output: """
            http://127.0.0.1:1
            http://127.0.0.1:\(ports[0])
            Debugger listening on ws://127.0.0.1:\(ports[3])/test
            """)
            XCTAssertEqual(Set(listeners.map(\.port)), Set(ports.prefix(3)))
            XCTAssertEqual(listeners.first { $0.port == ports[1] }?.host, "::1")
            let listener = try XCTUnwrap(listeners.first)
            let owned = await detector.owns(listener)
            XCTAssertTrue(owned)
            await detector.terminate()
            let revoked = await detector.owns(listener)
            XCTAssertFalse(revoked)
            for _ in 0..<20 where listener.stillListening {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertFalse(listener.stillListening)
        } catch {
            await detector.terminate()
            throw error
        }
    }
}
