import CryptoKit
import Darwin
import Foundation
import RxCodeCore

/// ValkeyLite packages a standalone server for both Mac architectures.
/// Pin both the wheel and its executable so reuse never trusts a local receipt.
nonisolated enum StudioCacheInstaller {
    static let version = "9.2.2"
    #if arch(arm64)
    private static let architecture = "arm64"
    private static let asset = "ee/00/399fd6b5bb2759cf2654d1cbf093ccd8d72adbd62991349507199f0b3850/valkeylite-9.2.2-py3-none-macosx_11_0_arm64.whl"
    private static let archiveSHA = "f703e2de0f5d6332e01fb8880085b23e3de07dbdef5a373d0dbc88fa193f325e"
    private static let binarySHA = "42b0951ee0f633ca4c8137653c62befcf61bb9bea024c94b10d1713589615a46"
    #else
    private static let architecture = "x86_64"
    private static let asset = "06/23/76a8bd05786b047c7fcb260daef6a2057401a51ec5fac9800a4d42a2704b/valkeylite-9.2.2-py3-none-macosx_10_13_x86_64.whl"
    private static let archiveSHA = "5acc6411a36ac42525ff004e4fff6df39fd9b89c6754950688fc51b3d2e2ad84"
    private static let binarySHA = "2980989166e6bd4849294d1ccf315e78944fc17ab9736ff147b61860c98f321d"
    #endif

    static func verify(_ url: URL, digest: String) throws {
        try Task.checkCancellation()
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == digest else {
            throw DesignFormatError("Valkey failed SHA-256 checksum verification.")
        }
    }

    static func install(
        in root: URL = AppSupport.bundleScopedURL,
        tracking: @escaping @Sendable (UUID) -> Void
    ) async throws -> URL {
        let directory = root.appending(path: "Components/Valkey/\(version)/\(architecture)")
        let destination = directory.appending(path: "valkey-server")
        if FileManager.default.isExecutableFile(atPath: destination.path),
           (try? verify(destination, digest: binarySHA)) != nil { return destination }

        // Require distribution review and clean Mac testing before shipping managed downloads.
        #if DEBUG
        return try await DownloadCenter.track("Valkey \(version)", kind: .component) { item in
            let files = FileManager.default
            tracking(item)
            let staging = directory.appending(path: ".install-\(UUID())")
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: staging) }
            let archive = staging.appending(path: "valkey.zip")
            let url = URL(string: "https://files.pythonhosted.org/packages/\(asset)")!
            _ = try await LocalModelDownloader().download(url, to: archive) { received, total in
                DownloadCenter.update(item, phase: .downloading, receivedBytes: received, totalBytes: total)
            }
            await MainActor.run { DownloadCenter.shared.update(item, phase: .installing) }
            try verify(archive, digest: archiveSHA)
            let output = try await WebDesignProcess.run(
                executable: "/usr/bin/ditto", arguments: ["-x", "-k", archive.path, staging.path],
                cwd: staging, environment: [:], timeout: .seconds(30)
            )
            guard output.exitCode == 0 else { throw DesignFormatError("Could not extract Valkey.") }
            let binary = staging.appending(path: "valkeylite/_binaries/darwin-\(architecture)/valkey-server")
            let license = staging.appending(path: "valkeylite-\(version).dist-info/licenses/LICENSE")
            try verify(binary, digest: binarySHA)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            try Data(contentsOf: license).write(to: directory.appending(path: "LICENSE"), options: .atomic)
            try Task.checkCancellation()
            guard rename(binary.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return destination
        }
        #else
        throw DesignFormatError("Managed Valkey downloads are pending release validation. Choose a local valkey-server or redis-server executable.")
        #endif
    }
}
