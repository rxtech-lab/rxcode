import Foundation

/// A link from Flowcy's guided setup on the web. Opening one only shows a sheet;
/// linking, installing and signing in all wait for the user.
nonisolated struct FlowcySetupLink: Identifiable, Equatable {
    struct Server: Equatable {
        let host: String
        let user: String
        let port: String
        let useKey: Bool
    }

    enum Destination: Equatable {
        /// A browser asks to chat with a computer. `client` is that browser's public key.
        case runtime(request: UUID, client: String, server: Server?)
        case pairedLinux(request: UUID, client: String)
        case agents, mcp, skills
    }

    let destination: Destination
    /// What to look for in the catalog.
    var query: String?
    /// A paired Linux machine, or nil for this Mac.
    var machine: String?
    let id = UUID()

    init?(_ url: URL) {
        guard url.scheme == "flowcy", url.host == "setup",
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let names = (components.queryItems ?? []).map(\.name)
        guard Set(names).count == names.count else { return nil }
        func value(_ name: String) -> String? {
            let text = components.queryItems?.first { $0.name == name }?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
        switch url.path {
        case "/runtime", "/linux", "/paired-linux":
            guard let request = value("request").flatMap(UUID.init(uuidString:)),
                  let client = value("client"), Self.isKey(client) else { return nil }
            var server: Server?
            if url.path == "/linux" {
                guard names.allSatisfy({ ["request", "client", "host", "user", "port", "auth"].contains($0) }),
                      let host = value("host"), host.range(of: #"^[A-Za-z0-9:][A-Za-z0-9.:-]{0,252}$"#, options: .regularExpression) != nil,
                      let user = value("user"), user.range(of: #"^[A-Za-z_][A-Za-z0-9_.-]{0,31}$"#, options: .regularExpression) != nil,
                      let auth = value("auth"), auth == "key" || auth == "password" else { return nil }
                let port = value("port") ?? ""
                guard !names.contains("port") || (UInt16(port) ?? 0) > 0 else { return nil }
                server = Server(host: host, user: user, port: port, useKey: auth == "key")
            } else if names.count != 2 { return nil }
            destination = url.path == "/paired-linux"
                ? .pairedLinux(request: request, client: client)
                : .runtime(request: request, client: client, server: server)
            return
        case "/agents": destination = .agents
        case "/mcp": destination = .mcp
        case "/skill": destination = .skills
        default: return nil
        }
        guard names.allSatisfy({ $0 == "q" || $0 == "machine" }) else { return nil }
        query = value("q").map { String($0.prefix(100)) }
        if let machine = value("machine") {
            guard Self.isKey(machine) else { return nil }
            self.machine = machine
        }
    }

    private static func isKey(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
