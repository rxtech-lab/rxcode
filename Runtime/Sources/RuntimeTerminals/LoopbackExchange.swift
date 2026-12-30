#if os(macOS) || os(Linux)
import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// Sends one HTTP request to a program on this machine and returns its response.
public enum LoopbackExchange {
    @Sendable public static func send(port: UInt16, request: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try exchange(port: port, request: request) })
            }
        }
    }

    private static func exchange(port: UInt16, request: Data) throws -> Data {
        guard let fd = connectIPv4(port) ?? connectIPv6(port) else {
            throw RuntimeFailure("Nothing is waiting for this sign-in anymore. Start the sign-in again.")
        }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(20)
        var rest = request[...]
        while !rest.isEmpty {
            #if os(Linux)
                let flags = Int32(MSG_NOSIGNAL)
            #else
                let flags: Int32 = 0
            #endif
            let count = rest.withUnsafeBytes { Self.write(fd, $0, flags) }
            if count > 0 { rest = rest.dropFirst(count); continue }
            guard errno == EINTR, Date() < deadline else { throw RuntimeFailure("The sign-in could not be returned.") }
        }
        var response = Data()
        var bytes = [UInt8](repeating: 0, count: 65_536)
        while !HTTPExchange.isComplete(response: response), response.count <= HTTPExchange.responseLimit {
            guard Date() < deadline else { break }
            let count = recv(fd, &bytes, bytes.count, 0)
            if count > 0 { response.append(contentsOf: bytes.prefix(count)); continue }
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            break
        }
        guard !response.isEmpty, response.count <= HTTPExchange.responseLimit else {
            throw RuntimeFailure("The program did not answer the sign-in.")
        }
        return response
    }

    private static func write(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, _ flags: Int32) -> Int {
        #if canImport(Glibc)
            Glibc.send(fd, bytes.baseAddress, bytes.count, flags)
        #else
            Darwin.send(fd, bytes.baseAddress, bytes.count, flags)
        #endif
    }

    private static func open(_ family: Int32) -> Int32? {
        #if os(Linux)
            let fd = socket(family, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
        #else
            let fd = socket(family, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { return nil }
        #if !os(Linux)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private static func connectIPv4(_ port: UInt16) -> Int32? {
        guard let fd = open(AF_INET) else { return nil }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = port.bigEndian
        return connected(fd, &address)
    }

    /// Node programs that listen on "localhost" can use only this address.
    private static func connectIPv6(_ port: UInt16) -> Int32? {
        guard let fd = open(AF_INET6) else { return nil }
        var address = sockaddr_in6()
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_loopback
        address.sin6_port = port.bigEndian
        return connected(fd, &address)
    }

    private static func connected<Address>(_ fd: Int32, _ address: inout Address) -> Int32? {
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<Address>.size))
            }
        }
        if result == 0 { return fd }
        close(fd)
        return nil
    }
}
#endif
