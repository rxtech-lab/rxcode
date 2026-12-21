import Observation
import RxCodeCore
import SwiftUI

@MainActor @Observable
public final class DesignRuntime {
    public struct Sheet: Identifiable, Equatable {
        public let id: String
        public let detent: DesignMock.Detent
    }

    public let mock: DesignMock
    public private(set) var state: [String: JSONValue]
    public private(set) var baseScreenID: String
    public var path: [String] = []
    public var sheet: Sheet?
    public var sheetPath: [String] = []
    public private(set) var selectedTabs: [String: String] = [:]

    public init(_ mock: DesignMock) {
        self.mock = mock
        state = mock.initialState
        baseScreenID = mock.startScreenID
    }

    public var screenID: String { path.last ?? baseScreenID }
    public var visibleScreenID: String {
        var id = sheetPath.last ?? sheet?.id ?? screenID
        var seen = Set<String>()
        while seen.insert(id).inserted, let node = mock.screen(id)?.root, node.kind == .tabView,
              let tab = selectedTab(node), !seen.contains(tab) { id = tab }
        return id
    }

    public func selectedTab(_ node: DesignMock.Node) -> String? {
        selectedTabs[node.id] ?? node.tabs.first?["screenID"]?.stringValue
    }

    public func selectTab(_ id: String, in node: DesignMock.Node) { selectedTabs[node.id] = id }

    public func show(_ id: String) {
        guard mock.screen(id) != nil else { return }
        sheet = nil
        sheetPath = []
        path = []
        baseScreenID = id
    }

    public typealias Service = @Sendable (Data) async throws -> Data
    @ObservationIgnored private var service: Service?
    @ObservationIgnored private var versions = [String: JSONValue]()
    @ObservationIgnored private var reads = [String: DesignMock.Action]()
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    private static let readsAllowedOnLoad: Set<String> = [
        "database.tables", "database.rows", "cache.scan", "cache.get", "users.current", "containers.list"
    ]

    public func connect(_ service: @escaping Service) async throws {
        let current = UUID()
        generation = current
        pending?.cancel()
        self.service = nil
        let result = try await service(Data(#"{"op":"services"}"#.utf8))
        guard generation == current, !Task.isCancelled else { return }
        versions = try JSONDecoder().decode(JSONValue.self, from: result)["value"]?.objectValue ?? [:]
        self.service = service
        func bind(_ node: DesignMock.Node) {
            if node.kind == .text || node.kind == .image {
                for action in node.actions {
                    if case let .service(op, _, key) = action, Self.readsAllowedOnLoad.contains(op), reads[key] == nil {
                        reads[key] = action
                    }
                }
            }
            for child in node.children { bind(child) }
        }
        for screen in mock.screens { bind(screen.root) }
        for read in Array(reads.values) { run([read]) }
    }

    public func disconnect() {
        generation = UUID()
        pending?.cancel()
        service = nil
        versions.removeAll()
        reads.removeAll()
    }

    private func lookup(_ key: String, path: String?) -> JSONValue? {
        var result = state[key]
        for part in path?.split(separator: ".") ?? [] {
            if let index = Int(part), result?.arrayValue != nil { result = result?[index] }
            else { result = result?[String(part)] }
        }
        return result
    }

    func display(_ key: String, path: String?) -> String? {
        guard let value = lookup(key, path: path), !value.isNull else { return nil }
        return value.stringValue ?? value.description
    }

    private func resolve(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let values): return .object(values.mapValues(resolve))
        case .array(let values): return .array(values.map(resolve))
        case .string(let ref) where ref.hasPrefix("$"):
            let parts = ref.dropFirst().split(separator: ".", maxSplits: 1)
            guard let key = parts.first else { return value }
            return lookup(String(key), path: parts.count > 1 ? String(parts[1]) : nil) ?? .null
        default: return value
        }
    }

    private func request(_ op: String, _ args: JSONValue, _ key: String, then remaining: [DesignMock.Action]) {
        guard state[key] != nil else { return }
        guard let service else {
            state[key] = .object(["ok": .bool(false), "error": .string("Test Services disconnected.")])
            return
        }
        let version = versions[String(op.prefix { $0 != "." })] ?? .null
        let message = JSONValue.object(["op": .string(op), "args": resolve(args), "version": version])
        if op == "users.signIn", let password = args["password"]?.stringValue, password.hasPrefix("$") {
            state[String(password.dropFirst())] = .string("")
        }
        if Self.readsAllowedOnLoad.contains(op) {
            reads[key] = .service(op: op, args: args, key: key)
        } else { reads[key] = nil }
        let current = generation
        let previous = pending
        pending = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, self?.generation == current else { return }
            do {
                let reply = try await service(JSONEncoder().encode(message))
                guard let self, current == generation else { return }
                let response = try JSONDecoder().decode(JSONValue.self, from: reply)
                state[key] = response
                if response["ok"] == .bool(true) { run(remaining) }
            } catch {
                guard let self, current == generation else { return }
                state[key] = .object(["ok": .bool(false), "error": .string(error.localizedDescription)])
            }
        }
    }

    public func run(_ actions: [DesignMock.Action]) {
        for (index, action) in actions.enumerated() {
            switch action {
            case .service(let op, let args, let key):
                request(op, args, key, then: Array(actions.dropFirst(index + 1)))
                return
            case .navigate(let id):
                guard mock.screen(id) != nil else { continue }
                if sheet != nil { sheetPath.append(id) } else { path.append(id) }
            case .back:
                if sheet != nil {
                    if !sheetPath.isEmpty { sheetPath.removeLast() }
                } else if !path.isEmpty { path.removeLast() }
            case .presentSheet(let id, let detent):
                guard mock.screen(id) != nil else { continue }
                sheetPath = []
                sheet = Sheet(id: id, detent: detent)
            case .dismiss:
                sheet = nil
                sheetPath = []
            case .setState(let key, let value):
                if state[key] != nil { state[key] = value }
            case .toggleState(let key):
                if let value = state[key]?.boolValue { state[key] = .bool(!value) }
            }
        }
    }
}

public enum DesignDevice: String, CaseIterable, Identifiable, Sendable {
    case mac, iPhone, iPad, foldable
    public var id: Self { self }
    public var name: String {
        switch self { case .mac: "Mac"; case .iPhone: "iPhone"; case .iPad: "iPad"; case .foldable: "iPhone Duo" }
    }
    public var size: CGSize {
        switch self {
        case .mac: CGSize(width: 1024, height: 700)
        case .iPhone: CGSize(width: 393, height: 852)
        case .iPad: CGSize(width: 834, height: 1112)
        case .foldable: CGSize(width: 786, height: 820)
        }
    }
}

public extension EnvironmentValues {
    @Entry var designDevice: DesignDevice = .iPhone
}

public enum DesignInteraction: String, CaseIterable, Sendable { case select, interact }

