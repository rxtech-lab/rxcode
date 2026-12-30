#if os(macOS) || os(Linux)
import CTerminal
import Foundation
import RuntimeProtocol
import Synchronization

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// What to start in a terminal. The host decides where it runs.
public struct TerminalLaunch: Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]
    public var directory: String
    /// Ends what the program started elsewhere, such as in a container.
    public var stop: (@Sendable () -> Void)?
    /// Sends one HTTP request to a port on the loopback address the program sees.
    public var exchange: @Sendable (UInt16, Data) async throws -> Data

    public init(
        executable: String, arguments: [String], environment: [String: String], directory: String,
        stop: (@Sendable () -> Void)? = nil,
        exchange: @escaping @Sendable (UInt16, Data) async throws -> Data = LoopbackExchange.send
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
        self.stop = stop
        self.exchange = exchange
    }
}

/// A program on its own pseudoterminal. Reads and writes stay off the
/// cooperative thread pool.
final class TerminalProcess: Sendable {
    enum Event: Sendable {
        case output(Data)
        case ended(Int32)
    }

    let events: AsyncStream<Event>
    private let pid: pid_t
    private let writes = DispatchQueue(label: "app.rxlab.rxcode.terminal.write")
    /// Nil once closed, so a late write can't reach a reused descriptor.
    private let descriptor: Mutex<Int32?>
    private let running = Mutex(true)
    private let stopElsewhere: (@Sendable () -> Void)?

    init(_ launch: TerminalLaunch, size: RuntimeTerminalSize) throws {
        var argv: [UnsafeMutablePointer<CChar>?] = ([launch.executable] + launch.arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = launch.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        var master: Int32 = -1
        let result = rxterminal_spawn(
            &pid, &master, launch.executable, &argv, &envp, launch.directory, size.columns, size.rows)
        guard result == 0 else {
            throw RuntimeFailure("Could not start the terminal: \(String(cString: strerror(result))).")
        }
        let fd = master
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.pid = pid
        descriptor = Mutex(fd)
        stopElsewhere = launch.stop
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        events = stream
        let thread = Thread { [self] in
            continuation.yield(.ended(follow(fd) { continuation.yield(.output($0)) }))
            continuation.finish()
        }
        thread.name = "RxCode terminal"
        thread.start()
    }

    /// Returns the exit status once the program itself ends. A background child
    /// can keep the terminal open for longer.
    private func follow(_ fd: Int32, output: (Data) -> Void) -> Int32 {
        var bytes = [UInt8](repeating: 0, count: 32_768)
        func drain() -> Bool {
            var received = false
            while true {
                let count = read(fd, &bytes, bytes.count)
                if count > 0 {
                    output(Data(bytes.prefix(count)))
                    received = true
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    return received
                }
            }
        }
        var status: Int32 = 0
        while true {
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&event, 1, 100)
            let received = drain()
            let ended = waitpid(pid, &status, WNOHANG)
            if ended == pid || (ended < 0 && errno == ECHILD) { break }
            // A hung-up terminal is always ready, so don't spin until the exit.
            if !received, event.revents & Int16(POLLHUP | POLLERR) != 0 { usleep(20_000) }
        }
        running.withLock { $0 = false }
        _ = drain()
        descriptor.withLock { $0 = nil }
        // Let a write that already holds the descriptor finish first.
        writes.async { close(fd) }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    func write(_ data: Data) {
        writes.async { [self] in
            guard let fd = descriptor.withLock({ $0 }) else { return }
            var rest = data[...]
            let deadline = Date().addingTimeInterval(10)
            while !rest.isEmpty, running.withLock({ $0 }), Date() < deadline {
                #if canImport(Glibc)
                    let count = rest.withUnsafeBytes { Glibc.write(fd, $0.baseAddress, $0.count) }
                #else
                    let count = rest.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                #endif
                if count > 0 {
                    rest = rest.dropFirst(count)
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&event, 1, 200)
                } else if errno != EINTR {
                    return
                }
            }
        }
    }

    func resize(_ size: RuntimeTerminalSize) {
        descriptor.withLock { fd in
            if let fd { _ = rxterminal_resize(fd, size.columns, size.rows) }
        }
    }

    func stop() {
        stopElsewhere?()
        signal(SIGHUP)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in signal(SIGKILL) }
    }

    /// An interactive shell gives each job its own group, so include the one in front.
    private func signal(_ number: Int32) {
        // The exit is only collected after this flag changes, so the ID can't be reused yet.
        running.withLock { running in
            guard running else { return }
            let front = descriptor.withLock { $0.map { tcgetpgrp($0) } } ?? -1
            if front > 1, front != pid { kill(-front, number) }
            kill(-pid, number)
        }
    }
}
#endif
