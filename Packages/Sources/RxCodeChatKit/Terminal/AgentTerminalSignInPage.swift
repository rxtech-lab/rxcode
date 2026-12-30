import Network
import RuntimeProtocol
import SwiftUI

/// Signs a program in with the browser on this device. If the page returns to
/// `localhost`, this device takes the program's place and passes the return on
/// to the machine that the program runs on.
struct AgentTerminalSignInPage: View {
    @Environment(\.openURL) private var openURL
    let model: AgentTerminals
    let terminal: UUID
    let request: RuntimeTerminalRequest
    let done: () -> Void
    @State private var listener = SignInReturnListener()
    @State private var browser: URL?
    @State private var hasOpened = false
    @State private var hasReturned = false
    @State private var failure: String?

    private var isForwarded: Bool { request.redirect != nil && !model.isLocal }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "person.badge.key").font(.system(size: 40)).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                MarkdownContentView(text: request.message, expandsHorizontally: false)
                    .frame(maxWidth: 380)
                if let code = request.code {
                    Text(verbatim: code).font(.title.monospaced().weight(.semibold)).tracking(2)
                        .textSelection(.enabled).privacySensitive()
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.quaternary, in: .rect(cornerRadius: 10))
                    Text(hasOpened ? "Copied. Paste it on the sign-in page." : "Enter this code on the sign-in page.", bundle: .module)
                        .font(.callout).foregroundStyle(.secondary)
                }
                if hasReturned {
                    ProgressView { Text("Finishing sign-in…", bundle: .module) }
                } else {
                    Button(action: open) {
                        Label { Text("Open \(request.url?.host() ?? "")", bundle: .module) } icon: { Image(systemName: "safari") }
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    if hasOpened {
                        Button(action: done) { Text("I’ve Signed In", bundle: .module) }.controlSize(.large)
                    }
                    Text(isForwarded
                        ? "This page closes by itself after you sign in. Your password stays with the website."
                        : "Return here after you sign in. Your password stays with the website.", bundle: .module)
                        .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: 340)
                }
                if let failure {
                    Label { Text(verbatim: failure) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .font(.callout).foregroundStyle(.red)
                }
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sensoryFeedback(.impact(weight: .light), trigger: browser)
        .sensoryFeedback(.success, trigger: hasReturned) { $1 }
        #if os(iOS)
        .sheet(item: Binding(get: { browser.map(BrowserPage.init) }, set: { if $0 == nil { browser = nil } })) {
            LoginSafari(url: $0.url).ignoresSafeArea()
        }
        #endif
        .onDisappear { listener.stop() }
    }

    private struct BrowserPage: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private func open() {
        guard let url = request.url else { return }
        failure = nil
        if let code = request.code { copyToPasteboard(code) }
        guard isForwarded, let redirect = request.redirect else { return show(url) }
        listener.start(redirect) { data in
            guard let response = try await model.perform(.signInReturn(terminal, request: request.id, data)).response
            else { throw RuntimeFailure("Missing sign-in response") }
            return response
        } ready: {
            show(url)
        } returned: {
            hasReturned = true
            browser = nil
        } failed: {
            failure = $0 ?? String(localized: "The local sign-in port is busy. Close other sign-in windows and try again.", bundle: .module)
            browser = nil
        }
    }

    private func show(_ url: URL) {
        hasOpened = true
        #if os(iOS)
        browser = url
        #else
        openURL(url)
        #endif
    }
}

/// Takes the program's place on this device's loopback address while one
/// sign-in is open. Requests and responses cross the encrypted connection.
@MainActor final class SignInReturnListener {
    typealias Exchange = @MainActor (Data) async throws -> Data

    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var finishing: Task<Void, Never>?

    func start(
        _ redirect: LoopbackRedirect, exchange: @escaping Exchange, ready: @escaping @MainActor () -> Void,
        returned: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String?) -> Void
    ) {
        stop()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: redirect.port) else { return failed(nil) }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        guard let server = try? NWListener(using: parameters) else { return failed(nil) }
        listener = server
        server.stateUpdateHandler = { [weak self, weak server] state in
            Task { @MainActor in
                guard let self, let server, self.listener === server else { return }
                switch state {
                case .ready: ready()
                case .failed:
                    self.stop()
                    failed(nil)
                default: break
                }
            }
        }
        server.newConnectionHandler = { [weak self, weak server] client in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.connections.count < 8 else {
                    client.cancel()
                    return
                }
                let id = UUID()
                self.connections[id] = client
                client.start(queue: .global(qos: .userInitiated))
                await self.serve(client, redirect, exchange, returned, failed)
                self.connections[id] = nil
            }
        }
        server.start(queue: .global(qos: .userInitiated))
    }

    private func serve(
        _ client: NWConnection, _ redirect: LoopbackRedirect, _ exchange: Exchange,
        _ returned: @escaping @MainActor () -> Void, _ failed: @escaping @MainActor (String?) -> Void
    ) async {
        var request = Data()
        while !HTTPExchange.isComplete(request: request) {
            guard request.count <= HTTPExchange.requestLimit, let part = await Self.receive(client) else {
                return client.cancel()
            }
            request.append(part)
        }
        guard let path = redirect.forwarding(request)?.path else { return client.cancel() }
        // The page can load more from the program before the sign-in is complete.
        let wasFinishing = finishing != nil
        finishing?.cancel()
        do {
            let response = try await exchange(request)
            await Self.send(response, to: client)
            guard listener != nil, wasFinishing || path == redirect.path else { return }
            finishing = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                stop()
                returned()
            }
        } catch {
            client.cancel()
            guard listener != nil, path == redirect.path else { return }
            stop()
            failed(error.localizedDescription)
        }
    }

    private nonisolated static func receive(_ client: NWConnection) async -> Data? {
        await withCheckedContinuation { done in
            client.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                done.resume(returning: data?.isEmpty == false ? data : nil)
            }
        }
    }

    private nonisolated static func send(_ data: Data, to client: NWConnection) async {
        await withCheckedContinuation { done in
            client.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                done.resume()
            })
        }
        client.cancel()
    }

    func stop() {
        listener?.cancel()
        listener = nil
        finishing = nil
        for client in connections.values { client.cancel() }
        connections.removeAll()
    }
}
