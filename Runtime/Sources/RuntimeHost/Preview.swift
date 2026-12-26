import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// A service must be shared locally first. The network peer never supplies a
/// hostname, an address, a socket descriptor or a forwarding destination.
final class PreviewStream {
    let owner: String
    let port: UInt16
    let fd: Int32
    private var connecting: Bool
    var next = 0
    var buffered = Data()
    var lastUsed = Date()

    init(owner: String, port: UInt16) throws {
        self.owner = owner
        self.port = port
        #if os(Linux)
            let flags = Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue | SOCK_NONBLOCK.rawValue)
        #else
            let flags = SOCK_STREAM
        #endif
        let sock = socket(AF_INET, flags, 0)
        guard sock >= 0 else { throw RuntimeFailure("Cannot open preview") }
        #if !os(Linux)
            _ = fcntl(sock, F_SETFD, FD_CLOEXEC)
            _ = fcntl(sock, F_SETFL, O_NONBLOCK)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = port.bigEndian
        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 || errno == EINPROGRESS else {
            close(sock)
            throw RuntimeFailure("Preview unavailable")
        }
        connecting = connected != 0
        fd = sock
    }
    deinit { close(fd) }

    func exchange(sequence: Int, data: Data) throws -> Data? {
        guard sequence == next, data.count <= 65_536, buffered.count + data.count <= 524_288 else {
            throw RuntimeFailure("Preview out of sequence or overloaded")
        }
        next += 1
        lastUsed = .now
        buffered.append(data)
        if connecting {
            // A nonblocking connect can still be pending on the first exchange.
            var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&event, 1, 0)
            if ready == 0 || (ready < 0 && errno == EINTR) { return Data() }
            guard ready > 0, event.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { return nil }
            connecting = false
        }
        if !buffered.isEmpty {
            let count = buffered.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                buffered.removeFirst(count)
            } else if errno != EWOULDBLOCK && errno != EAGAIN {
                return nil
            }
        }
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let count = recv(fd, &bytes, bytes.count, 0)
        if count > 0 { return Data(bytes.prefix(count)) }
        if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return Data() }
        return nil
    }
}

extension Runtime {
    public func share(_ port: UInt16, enabled: Bool) throws {
        guard port >= 1024 else { throw RuntimeFailure("Select an unprivileged development port") }
        shares[port] = enabled ? Date().addingTimeInterval(3600) : nil
        sweep()
        if enabled {
            Task {
                try? await Task.sleep(for: .seconds(3600))
                sweep()
            }
        }
    }

    func sweep() {
        logins = logins.filter { _, login in
            state.devices[login.owner]?.contains(.agents) == true && login.expires > Date()
        }
        shares = shares.filter { $0.value > Date() }
        streams = streams.filter { _, stream in
            shares[stream.port] != nil && state.devices[stream.owner]?.contains(.previews) == true
                && stream.lastUsed.timeIntervalSinceNow > -60
        }
    }

    func preview(_ operation: RuntimePreview, device: String) throws -> RuntimeReply {
        sweep()
        var reply = RuntimeReply()
        switch operation {
        case .list: reply.ports = shares.keys.sorted()
        case .open(let id, let port):
            guard shares[port] != nil, streams.count < 32, streams[id] == nil else {
                throw RuntimeFailure("Port is not shared")
            }
            streams[id] = try PreviewStream(owner: device, port: port)
            if streams.count == 1 {
                Task {
                    while !streams.isEmpty {
                        try? await Task.sleep(for: .seconds(15))
                        sweep()
                    }
                }
            }
        case .exchange(let id, let sequence, let bytes):
            guard let stream = streams[id], stream.owner == device else {
                throw RuntimeFailure("Preview closed")
            }
            reply.data = try stream.exchange(sequence: sequence, data: bytes)
            if reply.data == nil { streams[id] = nil }
        case .close(let id):
            guard streams[id]?.owner == device else { throw RuntimeFailure("Preview closed") }
            streams[id] = nil
        }
        return reply
    }
}
