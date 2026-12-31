import Network
import RuntimeProtocol
import Foundation

/// One browser return for a sign-in initiated in this sheet. No cookies,
/// headers or response body cross the paired connection.
@MainActor final class RuntimeLoginListener {
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]

    func start(_ redirect: LoginRedirect, ready: @escaping @MainActor () -> Void,
               receive: @escaping @MainActor (String) -> Void, failed: @escaping @MainActor () -> Void) {
        stop()
        do {
            let parameters = NWParameters.tcp
            guard let port = NWEndpoint.Port(rawValue: redirect.port) else { failed(); return }
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            let server = try NWListener(using: parameters)
            listener = server
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready: ready()
                    case .failed: self.stop(); failed()
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] client in
                Task { @MainActor in
                    guard let self, let server, self.listener === server, self.connections.count < 6 else {
                        client.cancel()
                        return
                    }
                    let id = UUID()
                    self.connections[id] = client
                    client.start(queue: .global(qos: .utility))
                    self.read(client, id: id, bytes: Data(), redirect: redirect, receive: receive)
                }
            }
            server.start(queue: .global(qos: .utility))
        } catch { failed() }
    }

    private func read(_ client: NWConnection, id: UUID, bytes: Data,
                      redirect: LoginRedirect, receive: @escaping @MainActor (String) -> Void) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.connections[id] != nil else { return }
                let buffer = bytes + (data ?? Data())
                if error == nil, !done, buffer.count < 16384, !buffer.contains(10) {
                    self.read(client, id: id, bytes: buffer, redirect: redirect, receive: receive)
                    return
                }
                self.connections[id] = nil
                let line = String(decoding: buffer.prefix { $0 != 13 && $0 != 10 }, as: UTF8.self)
                let parts = line.components(separatedBy: " ")
                guard parts.count == 3, parts[0] == "GET", redirect.accepts(parts[1]) else { client.cancel(); return }
                self.stop()
                receive(parts[1])
                let hasError = URLComponents(string: parts[1])?.queryItems?.contains { $0.name == "error" } == true
                client.send(content: RuntimeLoginPage.response(hasError: hasError),
                            completion: .contentProcessed { _ in client.cancel() })
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for client in connections.values { client.cancel() }
        connections.removeAll()
    }
}
