import Darwin
import Foundation

/// Reservations close the race between simultaneous RxCode starts. The child
/// binds the actual port, so an external process can still win that race.
actor RunPortAllocator {
    private var owners: [Int: UUID] = [:]

    func reserve(preferred: Int?, excluding: Set<Int>, executionID: UUID) throws -> Int {
        func available(_ port: Int) -> Bool {
            (1...65535).contains(port) && !excluding.contains(port) && owners[port] == nil
                && Self.canBind(port: UInt16(port))
        }

        if let preferred, available(preferred) {
            owners[preferred] = executionID
            return preferred
        }
        guard let port = (41000...49999).first(where: available) else {
            throw POSIXError(.EADDRINUSE)
        }
        owners[port] = executionID
        return port
    }

    func release(executionID: UUID) {
        owners = owners.filter { $0.value != executionID }
    }

    func reconcile(ports: Set<Int>, executionID: UUID) {
        release(executionID: executionID)
        for port in ports where owners[port] == nil {
            owners[port] = executionID
        }
    }

    private static func canBind(port: UInt16) -> Bool {
        var ipv4 = sockaddr_in()
        ipv4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        ipv4.sin_family = sa_family_t(AF_INET)
        ipv4.sin_port = port.bigEndian
        for address in [INADDR_LOOPBACK, INADDR_ANY] {
            ipv4.sin_addr = in_addr(s_addr: address.bigEndian)
            guard check(ipv4, family: AF_INET) else { return false }
        }

        var ipv6 = sockaddr_in6()
        ipv6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        ipv6.sin6_family = sa_family_t(AF_INET6)
        ipv6.sin6_port = port.bigEndian
        for address in [in6addr_loopback, in6addr_any] {
            ipv6.sin6_addr = address
            guard check(ipv6, family: AF_INET6) else { return false }
        }
        return true
    }

    private static func check<Address>(_ address: Address, family: Int32) -> Bool {
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return family == AF_INET6 && errno == EAFNOSUPPORT }
        defer { close(fd) }
        return withUnsafePointer(to: address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<Address>.size)) == 0
                    || (family == AF_INET6 && errno == EADDRNOTAVAIL)
            }
        }
    }
}
