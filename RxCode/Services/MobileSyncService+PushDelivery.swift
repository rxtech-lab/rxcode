import Foundation
import RxCodeSync

extension MobileSyncService {
    static func pushEndpointURL(from relayURL: URL) -> URL? {
        guard var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "ws":
            components.scheme = "http"
        case "wss":
            components.scheme = "https"
        case "http", "https":
            break
        default:
            return nil
        }

        var path = components.path
        if path.isEmpty || path == "/" {
            path = "/push"
        } else {
            let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let base = trimmed.split(separator: "/").last == "ws"
                ? trimmed.split(separator: "/").dropLast().joined(separator: "/")
                : trimmed
            path = "/" + ([base, "push"].filter { !$0.isEmpty }.joined(separator: "/"))
        }
        components.path = path
        components.queryItems = nil
        return components.url
    }

    func pushEndpointURL(for device: PairedDevice) -> URL? {
        if let relayURLString = device.relayURL, let deviceRelayURL = URL(string: relayURLString) {
            return Self.pushEndpointURL(from: deviceRelayURL)
        }
        return Self.pushEndpointURL(from: relayURL)
    }

    static func apnsEnvironmentForPush(_ device: PairedDevice) -> String? {
        normalizedAPNSEnvironment(device.apnsEnvironment)
    }

    static func pushProvider(for device: PairedDevice) -> String {
        let raw = device.pushProvider?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if raw?.isEmpty == false {
            return raw!
        }
        return (device.apnsToken?.isEmpty == false) ? "apns" : "unknown"
    }

    static func pushToken(for device: PairedDevice) -> String? {
        if let token = device.pushToken, !token.isEmpty {
            return token
        }
        return device.apnsToken
    }

    static func apnsToken(for device: PairedDevice) -> String? {
        if pushProvider(for: device) == "apns", let token = device.pushToken, !token.isEmpty {
            return token
        }
        return device.apnsToken
    }

    static func normalizedAPNSEnvironment(_ environment: String?) -> String? {
        guard let raw = environment?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty
        else { return nil }

        switch raw {
        case "production", "prod", "release":
            return "production"
        case "sandbox", "development", "dev", "debug":
            return "sandbox"
        default:
            return raw
        }
    }

    static func responseBodyString(_ data: Data) -> String {
        let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "Empty response" : raw
    }

    static func testNotificationCollapseID(for device: PairedDevice) -> String {
        "rxcode-test-\(device.pubkeyHex.prefix(32))"
    }

    /// Collapse repeated alerts for the same session + kind so a device shows
    /// the latest banner instead of stacking one per stream event.
    static func notificationCollapseID(for payload: NotificationPayload) -> String? {
        guard payload.notificationID == nil else { return nil }
        let scope = payload.sessionID ?? "global"
        return "rxcode-\(payload.kind.rawValue)-\(scope.prefix(48))"
    }
}
