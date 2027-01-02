import Foundation

/// A single reading. A successful round trip is useful even on older servers
/// that do not advertise a region.
public struct RelayMeasurement: Sendable, Equatable {
    public let region: String?
    public let milliseconds: Int?

    public init(region: String? = nil, elapsed: Duration? = nil) {
        self.region = Self.location(region)
        if let elapsed, elapsed >= .zero, elapsed < .seconds(30) {
            milliseconds = Int((Double(elapsed.components.seconds) * 1000
                                + Double(elapsed.components.attoseconds) / 1e15).rounded())
        } else {
            milliseconds = nil
        }
    }

    private static func location(_ raw: String?) -> String? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9 ._-]{0,47}/#) != nil,
              !["unknown", "unavailable", "null", "none"].contains(name.lowercased()) else { return nil }
        if name.wholeMatch(of: #/us-(gov-)?(east|west)-[0-9]+/#) != nil { return "United States (\(name))" }
        if name.count == 2, Locale.Region.isoRegions.contains(Locale.Region(name.uppercased())) {
            return Locale.current.localizedString(forRegionCode: name.uppercased()) ?? name
        }
        return name
    }

    public var summary: String {
        let timing = milliseconds.map { $0 == 0 ? "<1 ms" : "\($0) ms" } ?? "Latency unavailable"
        return "\(region ?? "Region unavailable") · \(timing)"
    }

    static func healthURL(_ relay: URL) -> URL? {
        guard var parts = URLComponents(url: relay, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        switch parts.scheme?.lowercased() {
        case "wss": parts.scheme = "https"
        case "ws": parts.scheme = "http"
        default: return nil
        }
        var path = parts.percentEncodedPath.split(separator: "/")
        if path.last == "ws" { path.removeLast() }
        parts.percentEncodedPath = "/" + (path + ["healthz"]).joined(separator: "/")
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// The paired-device SDK owns its socket. Label this as an endpoint check
    /// because a load balancer can route it to another replica.
    public static func checkEndpoint(_ relay: URL, session: URLSession = .shared) async -> Self {
        struct Health: Decodable { let ok: Bool; let region: String? }
        guard let url = healthURL(relay) else { return Self() }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        let start = ContinuousClock.now
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = start.duration(to: .now)
            guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200,
                  let health = try? JSONDecoder().decode(Health.self, from: data), health.ok else { return Self() }
            return Self(region: health.region, elapsed: elapsed)
        } catch {
            return Self()
        }
    }
}
