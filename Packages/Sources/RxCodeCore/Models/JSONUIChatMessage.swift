import Foundation

/// JSON can name a project or a thread within it. Only the host can resolve "current".
public struct JSONUIChatMessage: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        case current
        case project(UUID, thread: String?, device: String?)
    }

    public let text: String
    public let target: Target

    public init?(_ action: [String: JSONValue]) {
        guard action["type"] == "send_message",
              Set(action.keys).isSubset(of: ["type", "text", "projectId", "threadId", "threadUrl", "deviceId"]),
              let text = action["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf16.count <= 32_000 else { return nil }
        self.text = text
        for key in ["deviceId", "threadId"] where action[key] != nil {
            guard let id = action[key]?.stringValue, !id.isEmpty, id.count <= 1024,
                  id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return nil }
        }
        let device = action["deviceId"]?.stringValue
        if let raw = action["threadUrl"] {
            guard action["projectId"] == nil, action["threadId"] == nil,
                  let url = raw.stringValue.flatMap(URL.init(string:)), let link = ThreadDeepLink(url),
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.count == 2, url.user == nil, url.password == nil, url.port == nil, url.fragment == nil else { return nil }
            target = .project(link.projectID, thread: link.sessionID, device: device)
        } else if let raw = action["projectId"] {
            guard let project = raw.stringValue.flatMap(UUID.init(uuidString:)) else { return nil }
            target = .project(project, thread: action["threadId"]?.stringValue, device: device)
        } else {
            guard action["threadId"] == nil, device == nil else { return nil }
            target = .current
        }
    }
}

public enum JSONUIChatError: LocalizedError {
    case unavailable, stale, busy
    public var errorDescription: String? {
        switch self {
        case .unavailable: "This chat destination is unavailable. Check your access and connection."
        case .stale: "The conversation or paired device changed. Reopen the chat and try again."
        case .busy: "Wait for the current send to finish."
        }
    }
}
