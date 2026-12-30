import Foundation
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// Driven by the installer's process loop. Only counters and known stages leave
/// the host. Headers and package manager output can contain credentials.
final class InstallMonitor {
    private let pipe = Pipe()
    private let download: URL?
    private var pending = Data()
    private var sampleTime = ProcessInfo.processInfo.systemUptime
    private var sampleBytes: Int64 = 0
    private(set) var progress: RuntimeInstallation.Progress

    init(_ process: Process, download: URL? = nil) {
        self.download = download
        progress = .init(download == nil ? .resolving : .downloading)
        if download != nil {
            process.standardOutput = pipe
        } else {
            process.standardError = pipe
        }
    }

    deinit {
        // On Linux, Foundation may retain the process after its child exits.
        try? pipe.fileHandleForReading.close()
    }

    func poll() -> RuntimeInstallation.Progress {
        let fd = pipe.fileHandleForReading.fileDescriptor
        // Don't block on a quiet child or wait for a descendant to close stderr.
        if fcntl(fd, F_SETFL, O_NONBLOCK) == 0 {
            var bytes = [UInt8](repeating: 0, count: 16384)
            for _ in 0..<16 {
                let count = read(fd, &bytes, bytes.count)
                guard count > 0 else { break }
                pending.append(contentsOf: bytes.prefix(count))
                while let end = pending.firstIndex(of: 10) {
                    consume(String(decoding: pending[..<end], as: UTF8.self))
                    pending.removeSubrange(...end)
                }
                if pending.count > 16384 { pending.removeAll() }
            }
        }
        if let download,
           let size = try? FileManager.default.attributesOfItem(atPath: download.path)[.size] as? NSNumber {
            let bytes = size.int64Value
            progress.downloadedBytes = bytes
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = now - sampleTime
            if elapsed >= 1 {
                progress.bytesPerSecond = Int64(Double(max(0, bytes - sampleBytes)) / elapsed)
                sampleBytes = bytes
                sampleTime = now
            }
        }
        return progress
    }

    private func consume(_ line: String) {
        if download != nil {
            // curl also includes headers from redirects.
            if line.hasPrefix("HTTP/") { progress.totalBytes = nil }
            if line.lowercased().hasPrefix("content-length:"),
               let size = Int64(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespacesAndNewlines)),
               size > 0 {
                progress.totalBytes = size
            }
            return
        }

        // npm and uv fetch and unpack packages in parallel. Count completed
        // package fetches, never metadata requests or an estimated percentage.
        let message = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.hasPrefix("npm info run ") || message.hasPrefix("Prepared ") || message.hasPrefix("Installing ") {
            progress.phase = .installing
        } else if message.hasPrefix("npm http fetch GET 200 ") || message.hasPrefix("npm http cache ")
                    || message.hasPrefix("Downloading ") || message.hasPrefix("Downloaded ") {
            progress.phase = .downloading
            if message.contains(".tgz ") || message.hasPrefix("Downloaded ") {
                progress.packagesFetched = (progress.packagesFetched ?? 0) + 1
            }
        }
    }
}
