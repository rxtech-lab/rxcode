import ImageIO
import UIKit
import Foundation
import UniformTypeIdentifiers

/// Materialize provider URLs inside the callback. The host can revoke access
/// as soon as the callback returns, even while the share sheet is still open.
enum ShareImport {
    static func load(_ inputs: [NSExtensionItem], into stage: URL) async throws -> [AgentShare.Item] {
        var result: [AgentShare.Item] = []
        var files = 0
        for input in inputs {
            let providers = input.attachments ?? []
            if providers.isEmpty, let text = input.attributedContentText?.string, !text.isEmpty {
                result.append(.text(text))
            }
            for provider in providers {
                try Task.checkCancellation()
                let item = try await read(provider, into: stage)
                if case .file = item {
                    files += 1
                    guard files <= 10 else { throw ShareFailure.invalidSize }
                }
                result.append(item)
            }
        }
        guard !result.isEmpty else { throw ShareFailure.unsupported }
        return result
    }

    private static func read(_ provider: NSItemProvider, into stage: URL) async throws -> AgentShare.Item {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let name = provider.suggestedName
        if types.contains(.fileURL) || types.contains(.url) {
            let type: UTType = types.contains(.fileURL) ? .fileURL : .url
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, error in
                    continuation.resume(with: Result {
                        if let error { throw error }
                        guard let url = value as? URL ?? (value as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) })
                        else { throw ShareFailure.unsupported }
                        if url.isFileURL { return try copy(url, name: name, to: stage) }
                        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil
                        else { throw ShareFailure.unsupported }
                        return .link(url)
                    })
                }
            }
        }
        // Photos can vend several representations, including metadata and text.
        // Prefer the original image format and keep the original bytes.
        if let image = types.first(where: { $0.conforms(to: .image) }) {
            if image != .image {
                let file: AgentShare.Item? = try await withCheckedThrowingContinuation { continuation in
                    provider.loadFileRepresentation(forTypeIdentifier: image.identifier) { url, _ in
                        continuation.resume(with: Result {
                            try url.map { try copy($0, name: name, to: stage, image: image) }
                        })
                    }
                }
                if let file { return file }
            }
            // A UIKit host may supply public.image as a UIImage object. Its
            // file representation can be an object archive, not image bytes.
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadItem(forTypeIdentifier: image.identifier, options: nil) { value, error in
                    continuation.resume(with: Result {
                        if let url = value as? URL { return try copy(url, name: name, to: stage, image: image) }
                        guard let data = value as? Data ?? (value as? UIImage)?.pngData()
                        else { throw error ?? ShareFailure.unsupported }
                        guard !data.isEmpty, data.count <= AgentShareStore.maxBytes else { throw ShareFailure.invalidSize }
                        let id = UUID()
                        let target = stage.appending(path: id.uuidString)
                        try data.write(to: target, options: [.atomic, .completeFileProtection])
                        return .file(id: id, name: try photoName(name, source: target, hint: image))
                    })
                }
            }
        }
        // A named text document from Files must remain an attachment.
        if let type = types.first(where: { $0.conforms(to: .plainText) }),
           (name as NSString?)?.pathExtension.isEmpty != false {
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, error in
                    continuation.resume(with: Result {
                        if let error { throw error }
                        let text = value as? String ?? (value as? NSAttributedString)?.string
                            ?? (value as? Data).flatMap { String(data: $0, encoding: .utf8) }
                        guard let text, !text.isEmpty else { throw ShareFailure.unsupported }
                        return .text(text)
                    })
                }
            }
        }
        guard let type = types.first(where: { $0.conforms(to: .data) }) else { throw ShareFailure.unsupported }
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                continuation.resume(with: Result {
                    if let error { throw error }
                    guard let url else { throw ShareFailure.unsupported }
                    return try copy(url, name: name, to: stage)
                })
            }
        }
    }

    nonisolated private static func photoName(_ name: String?, source: URL, hint: UTType) throws -> String {
        let detected = CGImageSourceCreateWithURL(source as CFURL, nil)
            .flatMap { CGImageSourceGetType($0) as String? }.flatMap { UTType($0) }
        guard let type = detected ?? (hint == .image ? nil : hint), type.conforms(to: .image),
              let ext = type.preferredFilenameExtension else { throw ShareFailure.unsupported }
        let base = ((name ?? "") as NSString).lastPathComponent as NSString
        if UTType(filenameExtension: base.pathExtension) == type { return base as String }
        return (base.length == 0 ? "Photo" : base.deletingPathExtension) + "." + ext
    }

    nonisolated private static func copy(_ url: URL, name: String?, to stage: URL,
                                         image: UTType? = nil) throws -> AgentShare.Item {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ShareFailure.unsupported }
        guard let size = info.fileSize, size <= AgentShareStore.maxBytes else { throw ShareFailure.invalidSize }
        let id = UUID()
        let target = stage.appending(path: id.uuidString)
        try FileManager.default.copyItem(at: url, to: target)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: target.path)
        if let image { return .file(id: id, name: try photoName(name, source: target, hint: image)) }
        var filename = (name as NSString?)?.lastPathComponent ?? ""
        if filename.isEmpty { filename = url.lastPathComponent }
        if (filename as NSString).pathExtension.isEmpty && !url.pathExtension.isEmpty { filename += "." + url.pathExtension }
        return .file(id: id, name: filename)
    }
}
