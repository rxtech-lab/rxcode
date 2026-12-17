#if os(macOS)
import ExtensionFoundation
import Foundation
import os
@preconcurrency import XPC

public typealias ExtensionToolHandler = @Sendable (String, [String: String], RxCodeHost) async throws -> String

public struct ExtensionToolInvocation: Codable, Sendable {
    public let name: String
    public let arguments: [String: String]

    public init(name: String, arguments: [String: String]) {
        self.name = name
        self.arguments = arguments
    }
}

public typealias ExtensionUsageHandler = @Sendable (ExtensionUsageIntegration, RxCodeHost) async throws -> ExtensionUsageSnapshot

public typealias ExtensionModelAdapterHandler = @Sendable (ModelAdapterRequest) async throws -> ModelAdapterResponse

/// Use as a headless configuration, or as the connection handler in an AppExtensionSceneConfiguration.
public enum ExtensionService {
    @MainActor public static func configuration(
        scenes: [String], test: @escaping @Sendable (String) -> String
    ) -> ConnectionHandler {
        configuration(scenes: scenes, test: test, fetchUsage: nil)
    }

    @MainActor public static func configuration(
        scenes: [String], test: @escaping @Sendable (String) -> String, fetchUsage: ExtensionUsageHandler?
    ) -> ConnectionHandler {
        configuration(scenes: scenes, test: test, fetchUsage: fetchUsage, modelAdapter: nil)
    }

    @MainActor public static func configuration(
        scenes: [String], test: @escaping @Sendable (String) -> String, fetchUsage: ExtensionUsageHandler?,
        modelAdapter: ExtensionModelAdapterHandler?, tool: ExtensionToolHandler? = nil
    ) -> ConnectionHandler {
        let info = Bundle.main.infoDictionary
        let generation = (info?["RxCodeDevelopmentGeneration"] ?? info?["RxCodeSourceDigest"]) as? String
        let service = ServiceDispatcher(scenes: scenes, generation: generation, test: test, fetchUsage: fetchUsage, modelAdapter: modelAdapter, tool: tool)
        // AppExtensionSceneConfiguration delivers NSXPCConnection to its configuration.
        // The session listener is only reachable on a headless configuration.
        if !scenes.isEmpty {
            return ConnectionHandler(onConnection: { connection in
                connection.exportedInterface = NSXPCInterface(with: ExtensionServiceBootstrap.self)
                connection.exportedObject = SceneServiceListener(service: service)
                connection.resume()
                return true
            })
        }
        return ConnectionHandler { (incoming: XPCListener.IncomingSessionRequest) in
            incoming.accept { connection in ServicePeer(connection: connection, service: service) }
        }
    }
}

@objc(RxCodeExtensionServiceBootstrapV2)
public protocol ExtensionServiceBootstrap {
    func endpoint(reply: @escaping (NSXPCListenerEndpoint) -> Void)
}

/// ExtensionKit supplies a deferred connection. Vend a dedicated endpoint so
/// the host can pin the actual service connection before exchanging any data.
private final class SceneServiceListener: NSObject, ExtensionServiceBootstrap, NSXPCListenerDelegate {
    private let listener = NSXPCListener.anonymous()
    private let service: ServiceDispatcher

    init(service: ServiceDispatcher) {
        self.service = service
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    func endpoint(reply: @escaping (NSXPCListenerEndpoint) -> Void) { reply(listener.endpoint) }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.remoteObjectInterface = NSXPCInterface(with: ExtensionSceneHostEndpoint.self)
        connection.exportedInterface = NSXPCInterface(with: ExtensionServiceEndpoint.self)
        connection.exportedObject = SceneServicePeer(service: service, connection: connection)
        connection.resume()
        return true
    }
}

@objc(RxCodeExtensionServiceV2)
public protocol ExtensionServiceEndpoint {
    func request(_ data: Data, reply: @escaping @Sendable (Data?) -> Void)
}

private final class SceneServicePeer: NSObject, ExtensionServiceEndpoint {
    private let service: ServiceDispatcher
    private let host: RxCodeHost

    init(service: ServiceDispatcher, connection: NSXPCConnection) {
        self.service = service
        let sender = SceneSender(connection: connection)
        host = RxCodeHost { try await sender.send($0) }
    }

    func request(_ data: Data, reply: @escaping @Sendable (Data?) -> Void) {
        guard let request = try? JSONDecoder().decode(ExtensionRequest.self, from: data) else { reply(nil); return }
        Task { [service, host] in
            let response = await service.reply(to: request, host: host)
            reply(try? JSONEncoder().encode(response))
        }
    }
}

struct ServiceDispatcher: Sendable {
    let scenes: [String]
    let generation: String?
    let test: @Sendable (String) -> String
    let fetchUsage: ExtensionUsageHandler?
    let modelAdapter: ExtensionModelAdapterHandler?
    let tool: ExtensionToolHandler?

    func reply(to request: ExtensionRequest, host: RxCodeHost) async -> ExtensionResponse {
        do {
            try Task.checkCancellation()
            switch request.operation {
            case .hello:
                guard let generation, try request.decode(String.self) == generation else { throw ExtensionCallError.invalidRequest }
                return try ExtensionResponse(replyingTo: request, value: ExtensionHello(generation: generation, scenes: scenes))
            case .test:
                return try ExtensionResponse(replyingTo: request, value: test(request.decode(String.self)))
            case .invokeTool:
                let input = try request.decode(ExtensionToolInvocation.self)
                guard let tool else { throw ExtensionCallError.invalidRequest }
                let value = try await tool(input.name, input.arguments, host)
                guard value.utf8.count <= 1024 * 1024 else { throw ExtensionCallError.invalidRequest }
                return try ExtensionResponse(replyingTo: request, value: value)
            case .fetchUsage:
                guard let fetchUsage else { throw ExtensionCallError.invalidRequest }
                let integration = try request.decode(ExtensionUsageIntegration.self)
                let snapshot = try await fetchUsage(integration, host)
                try Task.checkCancellation()
                guard snapshot.id == integration.id, snapshot.pluginID == integration.pluginID,
                      snapshot.projectID == integration.projectID else { throw ExtensionCallError.invalidRequest }
                return try ExtensionResponse(replyingTo: request, value: snapshot)
            case .modelAdapter:
                let input = try request.decode(ModelAdapterRequest.self)
                guard let modelAdapter, input.version == ModelAdapterRequest.currentVersion else { throw ExtensionCallError.invalidRequest }
                return try await ExtensionResponse(replyingTo: request, value: modelAdapter(input))
            default: throw ExtensionCallError.invalidRequest
            }
        } catch let error as ExtensionCallError { return ExtensionResponse(replyingTo: request, error: error) }
        catch let error as ExtensionUsageFailure { return ExtensionResponse(replyingTo: request, failure: error) }
        catch is CancellationError { return ExtensionResponse(replyingTo: request, error: .extensionBlocked) }
        catch { return ExtensionResponse(replyingTo: request, error: .invalidRequest) }
    }
}

private final class ServicePeer: XPCPeerHandler, Sendable {
    private struct State {
        var closed = false
        var connection: XPCSession?
        var worker: Task<Void, Never>?
    }
    private let service: ServiceDispatcher
    private let host: RxCodeHost
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "app.rxlab.extension.provider-reply")

    init(connection: XPCSession, service: ServiceDispatcher) {
        self.service = service
        // Retain the Swift session wrapper while the peer is live. The native listener
        // can keep accepting requests after a weak wrapper has been released.
        let state = self.state
        state.withLock { $0.connection = connection }
        host = RxCodeHost { request in
            guard let connection = state.withLock({ $0.connection }) else { throw ExtensionCallError.extensionBlocked }
            let (stream, reply) = AsyncThrowingStream<ExtensionResponse, Error>.makeStream()
            defer { reply.finish() }
            try connection.send(request) { (result: Result<ExtensionResponse, Error>) in
                switch result {
                case .success(let value): reply.yield(value); reply.finish()
                case .failure(let error): reply.finish(throwing: error)
                }
            }
            var iterator = stream.makeAsyncIterator()
            guard let result = try await iterator.next() else { throw ExtensionCallError.extensionBlocked }
            try Task.checkCancellation()
            return result
        }
    }

    func handleIncomingRequest(_ message: XPCReceivedMessage) -> (any Encodable)? {
        guard message.expectsReply, let request = try? message.decode(as: ExtensionRequest.self) else { return nil }
        // XPC requires reply() inside the handoff closure. Moving that wait off the receiving queue
        // allows an asynchronous provider to call the host over the same session before it replies.
        return message.handoffReply(to: queue) { [self] in
            let finished = DispatchSemaphore(value: 0)
            let response = OSAllocatedUnfairLock<ExtensionResponse?>(initialState: nil)
            let started = state.withLock { state in
                guard !state.closed else { return false }
                state.worker = Task {
                    let value = await service.reply(to: request, host: host)
                    response.withLock { $0 = value }
                    finished.signal()
                }
                return true
            }
            if started { _ = finished.wait(timeout: .now() + 12) }
            let value = state.withLock { state in
                state.worker?.cancel()
                state.worker = nil
                return state.closed ? nil : response.withLock { $0 }
            }
            message.reply(value ?? ExtensionResponse(replyingTo: request, error: state.withLock { $0.closed } ? .extensionBlocked : .timeout))
        }
    }

    func handleCancellation(error: XPCRichError) {
        state.withLock {
            $0.closed = true
            $0.connection = nil
            $0.worker?.cancel()
        }
    }
}
#endif
