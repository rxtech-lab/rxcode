import Foundation
import RxCodeCore

extension FlowcyMediaModel {
    nonisolated func generationRequest(
        kind: MediaGenerationKind, prompt: String, options: [String: JSONValue], schema: JSONValue?
    ) throws -> (path: String, body: [String: JSONValue]) {
        guard supports(kind) else {
            throw IDEToolError.invalidArguments("\(alias) cannot generate \(kind.title.lowercased()).")
        }
        // File inputs are added separately, only after a studio-managed presigned upload.
        let reserved = ["images", "base64", "first_frame", "last_frame", "reference_images", "object_key", "options"]
        guard reserved.allSatisfy({ options[$0] == nil }) else {
            throw IDEToolError.invalidArguments("Pass text generation options only. Do not supply files, storage keys or nested options.")
        }
        var body = options
        body["model"] = .string(id)
        body["prompt"] = .string(prompt)
        switch kind {
        case .image:
            if let properties = schema?["properties"]?.objectValue {
                let nested = options.filter { properties[$0.key] != nil }
                for key in nested.keys { body[key] = nil }
                if !nested.isEmpty { body["options"] = .object(nested) }
            }
            return ("ai/images", body)
        case .video:
            body["aspect_ratio"] = options["aspect_ratio"] ?? "16:9"
            body["duration_seconds"] = options["duration_seconds"] ?? 8
            body["person_generation"] = options["person_generation"] ?? "allow_adult"
            return ("ai/videos", body)
        case .music:
            return ("ai/music", body)
        case .audio:
            let locale = options["locale"]?.stringValue ?? "en-US"
            return ("ai/speech", try speechBody(text: prompt, options: options, locale: locale))
        }
    }
}

extension FlowcyMediaClient {
    func pollMediaJob(_ id: String, kind: MediaGenerationKind, download: Bool) async throws -> JSONValue {
        guard kind == .video || kind == .music, id.hasPrefix("flowcy-"),
              id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw IDEToolError.invalidArguments("Use a Flowcy video or music job_id returned by this tool.")
        }
        let result = try await request("jobs/\(id)")
        guard download, result["status"]?.stringValue == "succeeded" else { return result }
        return try await Self.saveJobResult(result, kind: kind) { url, ext in
            let (file, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw IDEToolError.handlerFailed("Flowcy media download failed. Poll the same job again.")
            }
            return try await Self.storeDownload(file, extension: ext)
        }
    }

    static func saveJobResult(_ result: JSONValue, kind: MediaGenerationKind,
                              download: (URL, String) async throws -> String) async throws -> JSONValue {
        let mime = result["result_meta"]?["mimeType"]?.stringValue ?? ""
        let ext = kind == .video ? "mp4" : (mime.contains("wav") ? "wav" : "mp3")
        var output = result.objectValue ?? [:]
        var links = result["result_urls"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if links.isEmpty, let first = result["result_url"]?.stringValue { links = [first] }
        guard !links.isEmpty else { throw IDEToolError.handlerFailed("Flowcy returned no media download.") }
        var paths = [JSONValue]()
        for link in links {
            guard let url = URL(string: link), url.scheme == "https" else {
                throw IDEToolError.handlerFailed("Invalid Flowcy media download URL.")
            }
            paths.append(.string(try await download(url, ext)))
        }
        output["savedPath"] = paths.first
        output["paths"] = .array(paths)
        output["kind"] = .string(kind.rawValue)
        output["provider"] = "flowcy"
        // Keep temporary signed download credentials out of the agent transcript.
        output["result_url"] = nil
        output["result_urls"] = nil
        return .object(output)
    }

    nonisolated static func outputURL(extension ext: String) throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true).appendingPathComponent("RxCode/GeneratedMedia")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    @concurrent private static func storeDownload(_ file: URL, extension ext: String) async throws -> String {
        let destination = try outputURL(extension: ext)
        try FileManager.default.moveItem(at: file, to: destination)
        return destination.path
    }
}
