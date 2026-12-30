import Network
import RuntimeProtocol
import SwiftUI
import WebKit
import _WebKit_SwiftUI

/// A per-view, credentialed SOCKS endpoint for WebKit. Only the synthetic
/// preview host and the chosen port can open a runtime stream.
@MainActor @Observable
private final class PreviewProxy {
    let machine: ExecutionMachine
    let port: UInt16
    let host = "rxcode-preview.invalid"
    private let password = UUID().uuidString
    private var listener: NWListener?
    private var clients: [UUID: NWConnection] = [:]
    var page: WebPage?
    var error: String?

    init(machine: ExecutionMachine, port: UInt16) {
        self.machine = machine
        self.port = port
    }

    func start() {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let server = try NWListener(using: parameters)
            listener = server
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        if let local = server.port { self.open(local) }
                    case .failed: self.error = "Unable to start private preview."
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] client in
                Task { @MainActor in
                    guard let self, self.listener != nil, self.clients.count < 12 else {
                        client.cancel()
                        return
                    }
                    await self.serve(client)
                }
            }
            server.start(queue: .global(qos: .utility))
        } catch { self.error = error.localizedDescription }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for client in clients.values { client.cancel() }
        clients.removeAll()
        page = nil
    }

    private func open(_ local: NWEndpoint.Port) {
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: local))
        proxy.allowFailover = false
        proxy.applyCredential(username: "rxcode", password: password)
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [proxy]
        var config = WebPage.Configuration()
        config.websiteDataStore = store
        let browser = WebPage(configuration: config)
        page = browser
        if let url = URL(string: "http://\(host):\(port)/") { browser.load(URLRequest(url: url)) }
    }

    private func serve(_ client: NWConnection) async {
        let id = UUID()
        clients[id] = client
        client.start(queue: .global(qos: .utility))
        let directory = RuntimeDirectory.shared
        var opened = false
        defer {
            client.cancel()
            clients[id] = nil
            if opened { Task { _ = try? await directory.request(.preview(.close(id)), on: machine) } }
        }
        do {
            let greeting = try await read(client, 2)
            guard greeting[0] == 5, greeting[1] > 0, try await read(client, Int(greeting[1])).contains(2)
            else { return }
            try await write(client, Data([5, 2]))
            let auth = try await read(client, 2)
            guard auth == [1, 6], try await read(client, 6) == Array("rxcode".utf8),
                try await read(client, 1) == [UInt8(password.utf8.count)],
                try await read(client, password.utf8.count) == Array(password.utf8)
            else { return }
            try await write(client, Data([1, 0]))
            guard try await read(client, 5) == [5, 1, 0, 3, UInt8(host.utf8.count)],
                try await read(client, host.utf8.count) == Array(host.utf8),
                try await read(client, 2) == [UInt8(port >> 8), UInt8(port & 255)]
            else { return }
            _ = try await directory.request(.preview(.open(id, port)), on: machine)
            opened = true
            try await write(client, Data([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]))
            let buffer = Incoming()
            buffer.receive(client)
            var sequence = 0
            while clients[id] != nil, !buffer.ended {
                let bytes = buffer.take(client)
                let reply = try await directory.request(
                    .preview(.exchange(id, sequence, bytes)), on: machine)
                sequence += 1
                guard let data = reply.data else { return }
                if !data.isEmpty {
                    try await write(client, data)
                } else if bytes.isEmpty {
                    try await Task.sleep(for: .milliseconds(90))
                }
            }
        } catch {
            if opened && clients[id] != nil { self.error = "Preview disconnected or access expired." }
        }
    }

    private func read(_ client: NWConnection, _ count: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { callback in
            client.receive(minimumIncompleteLength: count, maximumLength: count) { bytes, _, _, _ in
                if let bytes, bytes.count == count {
                    callback.resume(returning: Array(bytes))
                } else {
                    callback.resume(throwing: URLError(.badServerResponse))
                }
            }
        }
    }

    private func write(_ client: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (callback: CheckedContinuation<Void, Error>) in
            client.send(
                content: data,
                completion: .contentProcessed { error in
                    if let error { callback.resume(throwing: error) } else { callback.resume() }
                })
        }
    }

    @MainActor private final class Incoming {
        var ended = false
        var data: Data?
        func receive(_ client: NWConnection) {
            client.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                [weak self] bytes, _, _, _ in
                Task { @MainActor in
                    self?.data = bytes
                    self?.ended = bytes?.isEmpty != false
                }
            }
        }
        func take(_ client: NWConnection) -> Data {
            guard let data else { return Data() }
            self.data = nil
            receive(client)
            return data
        }
    }
}

struct PrivatePreview: View {
    @State private var proxy: PreviewProxy
    init(machine: ExecutionMachine, port: UInt16) {
        _proxy = State(initialValue: PreviewProxy(machine: machine, port: port))
    }
    var body: some View {
        Group {
            if let error = proxy.error {
                ContentUnavailableView(
                    "Preview unavailable", systemImage: "network.slash", description: Text(error)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let page = proxy.page {
                WebView(page)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("\(proxy.machine.name) · localhost:\(String(proxy.port))")
        .onAppear { proxy.start() }
        .onDisappear { proxy.stop() }
    }
}
