import Foundation

/// Runs a binary archive download on its own `URLSession` so
/// `URLSessionDownloadDelegate` byte-progress callbacks are delivered.
/// `URLSession.download(from:delegate:)` only accepts a `URLSessionTaskDelegate`
/// and never invokes `urlSession(_:downloadTask:didWriteData:...)`.
nonisolated final class BinaryArchiveDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Progress: Sendable, Equatable {
        enum Phase: Sendable {
            case downloading, extracting, preparing
        }

        var phase: Phase
        var downloadedBytes: Int64 = 0
        var expectedBytes: Int64?
        var bytesPerSecond: Double?

        var fraction: Double? {
            guard phase == .downloading, let expectedBytes, expectedBytes > 0 else { return nil }
            return min(max(Double(downloadedBytes) / Double(expectedBytes), 0), 1)
        }
    }

    private let configuration: URLSessionConfiguration
    private let progress: (@Sendable (Progress) -> Void)?
    private let lock = NSLock()

    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var destinationURL: URL?
    private var response: URLResponse?
    private var transferError: Error?
    private var startedAt = Date()
    private var lastReportAt = Date.distantPast
    private var lastReportedBytes: Int64 = -1
    private var lastWrittenBytes: Int64 = 0
    private var lastExpectedBytes: Int64?
    private var speedSamples: [(time: Date, bytes: Int64)] = []

    /// Throttle delegate bursts while staying well below `DownloadCenter.byteUpdateInterval`
    /// so UI progress and throughput update smoothly without skipping windows.
    static let reportInterval: TimeInterval = 0.2

    init(
        configuration: URLSessionConfiguration,
        progress: (@Sendable (Progress) -> Void)?
    ) {
        self.configuration = configuration
        self.progress = progress
        super.init()
    }

    func download(from url: URL) async throws -> (URL, URLResponse) {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    self.continuation = continuation
                    self.startedAt = Date()
                    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                    self.session = session
                    let task = session.downloadTask(with: url)
                    self.downloadTask = task
                    task.resume()
                    if Task.isCancelled {
                        task.cancel()
                    }
                }
            }
        } onCancel: {
            lock.withLock { downloadTask }?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        let update: Progress? = lock.withLock {
            let learnedExpected = lastExpectedBytes == nil && expected != nil
            lastWrittenBytes = totalBytesWritten
            if let expected { lastExpectedBytes = expected }

            let effectiveExpected = lastExpectedBytes
            let reachedTotal = effectiveExpected.map { totalBytesWritten >= $0 } ?? false
            let isFirstReport = lastReportedBytes < 0
            let elapsedSinceReport = now.timeIntervalSince(lastReportAt)
            guard isFirstReport || learnedExpected || reachedTotal || elapsedSinceReport >= Self.reportInterval else {
                return nil
            }

            let speed = recordSampleAndComputeSpeed(bytes: totalBytesWritten, at: now, isComplete: reachedTotal)
            lastReportAt = now
            lastReportedBytes = totalBytesWritten
            return Progress(
                phase: .downloading,
                downloadedBytes: totalBytesWritten,
                expectedBytes: effectiveExpected,
                bytesPerSecond: speed
            )
        }
        if let update {
            progress?(update)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let response = downloadTask.response
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            lock.withLock {
                self.response = response
                self.transferError = URLError(.badServerResponse)
            }
            return
        }
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-archive-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: tempFile)
            lock.withLock {
                self.response = response
                self.destinationURL = tempFile
            }
        } catch {
            lock.withLock {
                self.response = response
                self.transferError = error
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        let result: (
            continuation: CheckedContinuation<(URL, URLResponse), Error>?,
            finalProgress: Progress?,
            destinationURL: URL?,
            response: URLResponse?,
            error: Error?
        ) = lock.withLock {
            defer {
                self.continuation = nil
                self.session = nil
                self.downloadTask = nil
            }
            let effectiveError = transferError ?? error
            var finalProgress: Progress?
            if effectiveError == nil, lastWrittenBytes > 0, lastReportedBytes != lastWrittenBytes {
                let now = Date()
                let speed = recordSampleAndComputeSpeed(bytes: lastWrittenBytes, at: now, isComplete: true)
                lastReportedBytes = lastWrittenBytes
                finalProgress = Progress(
                    phase: .downloading,
                    downloadedBytes: lastWrittenBytes,
                    expectedBytes: lastExpectedBytes,
                    bytesPerSecond: speed
                )
            }
            return (continuation, finalProgress, destinationURL, response ?? task.response, effectiveError)
        }

        if let finalProgress = result.finalProgress {
            progress?(finalProgress)
        }

        if let error = result.error {
            if let destinationURL = result.destinationURL {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            if let urlError = error as? URLError, urlError.code == .cancelled {
                result.continuation?.resume(throwing: CancellationError())
            } else {
                result.continuation?.resume(throwing: error)
            }
            return
        }

        guard let destinationURL = result.destinationURL, let response = result.response else {
            result.continuation?.resume(throwing: URLError(.badServerResponse))
            return
        }
        result.continuation?.resume(returning: (destinationURL, response))
    }

    /// Must be called while holding `lock`.
    private func recordSampleAndComputeSpeed(bytes: Int64, at now: Date, isComplete: Bool) -> Double? {
        if let last = speedSamples.last, bytes < last.bytes {
            speedSamples = []
        }
        speedSamples.append((now, bytes))
        while speedSamples.count > 2, now.timeIntervalSince(speedSamples[1].time) > 5 {
            speedSamples.removeFirst()
        }
        if speedSamples.count >= 2, let first = speedSamples.first, let last = speedSamples.last {
            let elapsed = last.time.timeIntervalSince(first.time)
            if elapsed > 0 {
                return Double(last.bytes - first.bytes) / elapsed
            }
        }
        if isComplete, bytes > 0 {
            let elapsed = now.timeIntervalSince(startedAt)
            if elapsed > 0 {
                return Double(bytes) / elapsed
            }
        }
        return nil
    }
}
