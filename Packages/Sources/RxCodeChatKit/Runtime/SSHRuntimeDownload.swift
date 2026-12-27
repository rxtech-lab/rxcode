#if os(macOS)
    import Foundation

    enum SSHRuntimeDownload {
        @MainActor static func archive(
            from url: URL, session: URLSession = .shared, progress: @escaping @MainActor (Int) -> Void
        ) async throws -> Data {
            try Task.checkCancellation()
            let (result, completion) = AsyncThrowingStream<Data, Error>.makeStream()
            let download = session.dataTask(with: url) { data, _, error in
                guard let data, error == nil else {
                    completion.finish(throwing: error ?? URLError(.badServerResponse))
                    return
                }
                completion.yield(data)
                completion.finish()
            }
            // Sample the task's byte counter while URLSession buffers the archive.
            download.resume()
            let monitor = Task {
                while true {
                    try await Task.sleep(for: .milliseconds(200))
                    try Task.checkCancellation()
                    progress(Int(download.countOfBytesReceived))
                }
            }
            defer {
                monitor.cancel()
                download.cancel()
            }

            var iterator = result.makeAsyncIterator()
            guard let data = try await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            progress(data.count)
            return data
        }
    }
#endif
