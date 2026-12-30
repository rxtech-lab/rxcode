import Foundation

/// A terminal an agent opened. The user can watch it, type into it and answer
/// what the agent asks for, from any paired device.
public struct RuntimeTerminal: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    /// The conversation or session that opened it.
    public let conversation: String
    public var title: String
    /// Nil for a plain shell.
    public var command: String?
    public let created: Date
    public var size: RuntimeTerminalSize
    public var ended = false
    public var exitCode: Int32?
    /// What the agent is waiting for the user to do.
    public var request: RuntimeTerminalRequest?

    public init(
        id: UUID = UUID(), conversation: String, title: String, command: String? = nil,
        created: Date = .now, size: RuntimeTerminalSize = .init(columns: 100, rows: 30)
    ) {
        self.id = id
        self.conversation = conversation
        self.title = title
        self.command = command
        self.created = created
        self.size = size
    }
}

public struct RuntimeTerminalRequest: Codable, Identifiable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// The user works in the terminal and hands it back.
        case takeover
        /// One value, typed into the terminal for the user.
        case input
        /// One of the options. The agent then selects it in the terminal.
        case choice
        /// A browser sign-in that the program in the terminal waits for.
        case signIn
    }

    public let id: UUID
    public let kind: Kind
    public let message: String
    /// The name of the input field.
    public var label: String?
    /// Passwords and codes. The agent never receives the value.
    public var secret: Bool
    public var options: [String]
    public var url: URL?
    /// A one-time code to enter on the sign-in page.
    public var code: String?

    public init(
        id: UUID = UUID(), kind: Kind, message: String, label: String? = nil, secret: Bool = false,
        options: [String] = [], url: URL? = nil, code: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.message = message
        self.label = label
        self.secret = secret
        self.options = options
        self.url = url
        self.code = code
    }

    /// Where the sign-in page returns to, if the program listens on its own machine.
    public var redirect: LoopbackRedirect? {
        kind == .signIn ? url.flatMap(LoopbackRedirect.init(authorization:)) : nil
    }
}

public enum RuntimeTerminalAnswer: Codable, Sendable, Equatable {
    case done
    case text(String)
    case option(Int)
    case declined
}

public enum RuntimeTerminalCommand: Codable, Sendable {
    case list(conversation: String)
    /// Output after an offset. `wait` holds the reply briefly until there is some.
    case output(UUID, after: Int, wait: Bool)
    case input(UUID, Data)
    case resize(UUID, RuntimeTerminalSize)
    case answer(UUID, request: UUID, RuntimeTerminalAnswer)
    /// One HTTP exchange with the port that the pending sign-in returns to.
    /// The host takes the port from the sign-in page, never from the caller.
    case signInReturn(UUID, request: UUID, Data)
    case close(UUID)
}

public struct RuntimeTerminalReply: Codable, Sendable {
    public var terminals: [RuntimeTerminal]
    public var output: Data?
    /// The offset after `output`.
    public var offset: Int?
    /// The requested output is gone, so `output` starts from a cleared screen.
    public var restarted: Bool?
    public var response: Data?

    public init(terminals: [RuntimeTerminal] = []) { self.terminals = terminals }
}

/// The loopback address a sign-in page sends the browser back to. Command line
/// tools name it in the page's query, most often as `redirect_uri`.
public struct LoopbackRedirect: Sendable, Equatable {
    public let port: UInt16
    public let path: String

    public init?(authorization: URL) {
        guard Self.isSignInPage(authorization),
            let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        let targets = items.compactMap { item -> (name: String, port: UInt16, path: String)? in
            guard let value = item.value, let target = URLComponents(string: value), target.scheme == "http",
                let host = target.host, Self.hosts.contains(host.lowercased()), target.user == nil,
                target.password == nil, let port = target.port.flatMap(UInt16.init(exactly:)), port >= 1024
            else { return nil }
            return (item.name, port, target.percentEncodedPath.isEmpty ? "/" : target.percentEncodedPath)
        }
        guard let target = targets.first(where: { $0.name == "redirect_uri" }) ?? targets.first else { return nil }
        port = target.port
        path = target.path
    }

    private static let hosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    public static func isSignInPage(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    /// A complete HTTP request from the browser that is addressed to this port,
    /// changed so the program closes the connection after its response.
    public func forwarding(_ request: Data) -> (path: String, request: Data)? {
        guard request.count <= HTTPExchange.requestLimit, HTTPExchange.isComplete(request: request),
            let head = HTTPExchange.head(of: request)
        else { return nil }
        let parts = head.lines[0].components(separatedBy: " ")
        guard parts.count == 3, ["GET", "POST", "HEAD", "OPTIONS"].contains(parts[0]), parts[1].hasPrefix("/"),
            parts[2].hasPrefix("HTTP/1.")
        else { return nil }
        // Another website can point its own name at this device. It can't change this header.
        let addressed = head.values("host")
        guard addressed.count == 1, Self.hosts.contains(where: { addressed[0].lowercased() == "\($0):\(port)" })
        else { return nil }
        let kept = head.lines.filter {
            let name = $0.lowercased()
            return !name.hasPrefix("connection:") && !name.hasPrefix("keep-alive:")
        }
        let data = Data((kept + ["Connection: close", "", ""]).joined(separator: "\r\n").utf8)
        return (parts[1].components(separatedBy: "?")[0], data + request[(request.startIndex + head.length)...])
    }
}

/// Just enough HTTP/1.1 to carry a sign-in return between two machines.
public enum HTTPExchange {
    public static let requestLimit = 256 * 1024
    public static let responseLimit = 1024 * 1024

    struct Head {
        let lines: [String]
        /// Including the blank line.
        let length: Int

        func values(_ name: String) -> [String] {
            lines.dropFirst().compactMap { line in
                guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == name else { return nil }
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
    }

    static func head(of message: Data) -> Head? {
        guard let end = message.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        return Head(
            lines: String(decoding: message[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n"),
            length: end.upperBound - message.startIndex)
    }

    public static func isComplete(request: Data) -> Bool {
        guard let head = head(of: request) else { return false }
        return request.count - head.length >= head.values("content-length").first.flatMap(Int.init) ?? 0
    }

    /// Without a length, the response ends with the connection.
    public static func isComplete(response: Data) -> Bool {
        guard let head = head(of: response), let length = head.values("content-length").first.flatMap(Int.init)
        else { return false }
        return response.count - head.length >= length
    }
}
