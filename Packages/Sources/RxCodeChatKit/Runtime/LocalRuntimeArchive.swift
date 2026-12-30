#if os(macOS)
    import CExtensionArchive
    import Darwin
    import Foundation
    import RuntimeProtocol

    /// Inspect the same bytes that will be sent over SSH, without extracting or running them on the Mac.
    nonisolated struct LocalRuntimeArchive: Sendable {
        let filename: String
        let version: String
        let architecture: String
        let data: Data
        let digest: String

        private static let limit = 512_000_000
        private static let invalid = RuntimeFailure(
            "Choose a Linux runtime .tar.gz built with make linux-runtime.")

        private init(filename: String, data: Data) throws {
            guard data.starts(with: [0x1f, 0x8b]) else { throw Self.invalid }
            (version, architecture) = try data.withUnsafeBytes(Self.inspect)
            self.filename = filename
            self.data = data
            digest = data.runtimeDigest
        }

        @concurrent
        static func read(_ url: URL) async throws -> Self {
            guard url.isFileURL else { throw invalid }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw RuntimeFailure("Choose a runtime archive you can read on this Mac.") }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_size > 0, info.st_size < limit,
                let data = try file.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size
            else { throw invalid }
            try Task.checkCancellation()
            return try Self(filename: url.lastPathComponent, data: data)
        }

        static func isLocalVersion(_ value: String) -> Bool {
            value.utf8.count <= 63 && value.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+-local(?:\.[0-9]+)?/) != nil
        }

        func validate(for serverArchitecture: String) throws {
            guard architecture == serverArchitecture else {
                throw RuntimeFailure(
                    "This archive is for \(architecture). Choose a Linux \(serverArchitecture) build for this server.")
            }
        }

        private static func inspect(_ bytes: UnsafeRawBufferPointer) throws -> (String, String) {
            guard let reader = archive_read_new() else { throw invalid }
            defer { archive_read_free(reader) }
            guard archive_read_support_filter_gzip(reader) == 0, archive_read_support_format_tar(reader) == 0,
                archive_read_open_memory(reader, bytes.baseAddress, bytes.count) == 0
            else { throw invalid }
            var remaining = Set(["VERSION", "rxcode", "rxcode-service"])
            var version: String?
            var architecture: String?
            var budget = Int64(limit)
            var entry: OpaquePointer?
            while true {
                try Task.checkCancellation()
                let status = archive_read_next_header(reader, &entry)
                if status == 1 { break } // ARCHIVE_EOF
                guard status == 0, let entry, let raw = archive_entry_pathname_utf8(entry),
                    let name = String(validatingCString: raw), remaining.remove(name) != nil,
                    archive_entry_filetype(entry) == S_IFREG, archive_entry_symlink(entry) == nil,
                    archive_entry_hardlink(entry) == nil
                else { throw invalid }
                let size = archive_entry_size(entry)
                guard size > 0, size <= budget else { throw invalid }
                budget -= size
                var header = [UInt8](repeating: 0, count: 64)
                let count = header.withUnsafeMutableBytes { archive_read_data(reader, $0.baseAddress, $0.count) }
                if name == "VERSION" {
                    guard count == size else { throw invalid }
                    var value = String(decoding: header.prefix(count), as: UTF8.self)
                    if value.hasSuffix("\n") { value.removeLast() }
                    guard isLocalVersion(value) else {
                        throw RuntimeFailure("Choose a test build with a -local version. Run make linux-runtime to build one.")
                    }
                    version = value
                } else {
                    guard count == header.count, archive_entry_perm(entry) & 0o100 != 0,
                        let cpu = linuxCPU(header), architecture == nil || architecture == cpu
                    else { throw invalid }
                    architecture = cpu
                }
            }
            guard remaining.isEmpty, let version, let architecture else { throw invalid }
            return (version, architecture)
        }

        /// Both binaries must be little-endian ELF64 executables or position-independent executables.
        private static func linuxCPU(_ header: [UInt8]) -> String? {
            guard header.starts(with: [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1]), [0, 3].contains(header[7]),
                [2, 3].contains(header[16]), header[17] == 0, header[19] == 0
            else { return nil }
            switch header[18] {
            case 62: return "x86_64"
            case 183: return "arm64"
            default: return nil
            }
        }
    }
#endif
