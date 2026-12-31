import CryptoKit
import Foundation
import Observation
import RxCodeCore

nonisolated enum FlowcyComponent: String, CaseIterable, Identifiable, Sendable {
    case mlx, player, robot, dog, cat, puff

    var id: String { rawValue }
    var isPet: Bool { self != .player && self != .mlx }
    private var manualOnlyKey: String { "FlowcyComponent.manualOnly." + rawValue }
    var manualOnly: Bool {
        get { UserDefaults.standard.bool(forKey: manualOnlyKey) }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: manualOnlyKey) }
    }
    var title: String {
        switch self {
        case .mlx: "MLX inference"
        case .player: "Simulator Design Player"
        default: rawValue.capitalized
        }
    }

    struct Pin: Decodable, Sendable {
        let tag, version, sha256: String
        let bytes: Int64
        let files: [String: String]
    }

    // The app signature covers the catalog. Only an app update may change these pins.
    static let catalog: [String: Pin] = {
        guard let url = Bundle.main.url(forResource: "FlowcyComponents", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: Pin].self, from: data)) ?? [:]
    }()

    var pin: Pin? { Self.catalog[rawValue] }
    var root: URL { AppSupport.bundleScopedURL.appending(path: "Components/\(rawValue)") }
    var folder: URL { root.appending(path: pin?.version ?? "missing") }
    func payload(in folder: URL) -> URL {
        switch self {
        case .player: folder.appending(path: "RxCodeDesignPlayer.app")
        case .mlx: folder.appending(path: "FlowcyMLX.app")
        default: folder
        }
    }

    func complete(at directory: URL) -> Bool {
        let fm = FileManager.default
        if isPet {
            return (1...4).allSatisfy { index in
                [".png", ".json", "-open.png"].allSatisfy { suffix in
                    fm.fileExists(atPath: directory.appending(path: "pet-\(rawValue)-\(index)" + suffix).path)
                }
            }
        }
        let executable = self == .mlx ? "Contents/MacOS/FlowcyMLX" : "RxCodeDesignPlayer"
        return fm.isExecutableFile(atPath: payload(in: directory).appending(path: executable).path)
    }

    var hasPreviousVersion: Bool {
        let versions = try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return versions?.contains { $0.lastPathComponent != pin?.version && complete(at: $0) } == true
    }
}

nonisolated enum ComponentError: LocalizedError {
    case missing, integrity, busy
    var errorDescription: String? {
        switch self {
        case .missing: "The component catalog is unavailable. Update Flowcy and try again."
        case .integrity: "The component failed verification. Download it again."
        case .busy: "A component operation is already in progress."
        }
    }
}

/// Installs into a sibling directory and only publishes a complete, verified version.
actor ComponentStore {
    static let shared = ComponentStore()
    private var downloads: [FlowcyComponent: Task<URL, Error>] = [:]

    func install(_ component: FlowcyComponent) async throws -> URL {
        if let task = downloads[component] { return try await task.value }
        guard let pin = component.pin else { throw ComponentError.missing }
        let directory = component.folder
        if component.complete(at: directory), (try? Self.verifyFiles(in: directory, pin: pin)) != nil {
            return component.payload(in: directory)
        }
        let task = Task {
            await ComponentActivity.shared.setBusy(component, true)
            return try await DownloadCenter.track(component.title, kind: .component) { item in
                let name = "Flowcy-\(component.rawValue)-\(pin.version).zip"
                let url = URL(string: "https://github.com/rxtech-lab/rxcode/releases/download/\(pin.tag)/\(name)")!
                let downloader = BinaryArchiveDownloader(configuration: .ephemeral) { progress in
                    DownloadCenter.update(item, phase: .downloading, receivedBytes: progress.downloadedBytes, totalBytes: pin.bytes)
                }
                let (archive, _) = try await downloader.download(from: url)
                defer { try? FileManager.default.removeItem(at: archive) }
                DownloadCenter.update(item, phase: .installing)
                return try Self.activate(component, pin: pin, archive: archive, destination: directory)
            }
        }
        downloads[component] = task
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        downloads[component] = nil
        if component.isPet, case .success = result { component.manualOnly = false }
        await ComponentActivity.shared.setBusy(component, false)
        return try result.get()
    }

    func remove(_ component: FlowcyComponent) async throws {
        guard downloads[component] == nil else { throw ComponentError.busy }
        let fm = FileManager.default
        if fm.fileExists(atPath: component.root.path) { try fm.removeItem(at: component.root) }
        if component.isPet { component.manualOnly = true }
        await ComponentActivity.shared.setBusy(component, false)
    }

    private static func digest(_ file: URL) throws -> String {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Check every native file before use, including the worker's Metal library.
    static func verifyFiles(in directory: URL, pin: FlowcyComponent.Pin) throws {
        guard !pin.files.isEmpty else { return }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        guard try directory.resourceValues(forKeys: keys).isSymbolicLink != true,
              let urls = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys)) else {
            throw ComponentError.integrity
        }
        var files = pin.files
        for case let url as URL in urls {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { throw ComponentError.integrity }
            if values.isDirectory == true { continue }
            // FileManager may expand /var to /private/var during enumeration.
            let name = url.pathComponents.suffix(urls.level).joined(separator: "/")
            guard values.isRegularFile == true, let hash = files.removeValue(forKey: name),
                  try digest(url) == hash else { throw ComponentError.integrity }
        }
        guard files.isEmpty else { throw ComponentError.integrity }
    }

    static func activate(_ component: FlowcyComponent, pin: FlowcyComponent.Pin, archive: URL, destination: URL) throws -> URL {
        try Task.checkCancellation()
        guard try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(pin.bytes),
              try digest(archive) == pin.sha256, component.isPet == pin.files.isEmpty else {
            throw ComponentError.integrity
        }
        let fm = FileManager.default
        let stage = destination.deletingLastPathComponent().appending(path: ".stage-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, stage.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ComponentError.integrity }
        try Task.checkCancellation()
        if component.isPet { try PetPackCodec.expand(stage, kind: component.rawValue) }
        try verifyFiles(in: stage, pin: pin)
        guard component.complete(at: stage) else { throw ComponentError.integrity }
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
        return component.payload(in: destination)
    }
}

@MainActor @Observable
final class ComponentActivity {
    static let shared = ComponentActivity()
    private(set) var busy = Set<FlowcyComponent>()
    private(set) var revision = 0

    func setBusy(_ component: FlowcyComponent, _ active: Bool) {
        if active { busy.insert(component); return }
        busy.remove(component)
        revision += 1
        if component.isPet {
            PetSpriteCache.shared.invalidatePresets()
            NotificationCenter.default.post(name: .agentArtworkChanged, object: self)
        }
    }
}
