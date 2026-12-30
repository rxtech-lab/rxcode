#if os(macOS)
    import Foundation
    import RuntimeProtocol
    import Testing
    @testable import RxCodeChatKit

    struct LocalRuntimeArchiveTests {
        @Test func acceptsOnlyLocalVersions() {
            #expect(LocalRuntimeArchive.isLocalVersion("0.1.4-local"))
            #expect(LocalRuntimeArchive.isLocalVersion("0.0.0-local.20261227170000"))
            for version in ["0.1.8", "0.1-local", "0.1.0-local.", "0.1.0-local.one", "0.1.0-local\n", "../0.1.0-local"] {
                #expect(!LocalRuntimeArchive.isLocalVersion(version))
            }
        }

        @Test(arguments: [UInt8(183), 62])
        func readsMetadataFromTheFiles(cpu: UInt8) async throws {
            let archive = try await Self.fixture(cpu: cpu)
            #expect(archive.filename == "renamed build.tar.gz")
            #expect(archive.version == "0.0.0-local.1234")
            #expect(archive.architecture == (cpu == 183 ? "arm64" : "x86_64"))
            #expect(archive.digest == archive.data.runtimeDigest)
            try archive.validate(for: archive.architecture)
            #expect(throws: RuntimeFailure.self) {
                try archive.validate(for: cpu == 183 ? "x86_64" : "arm64")
            }
        }

        enum Problem: CaseIterable {
            case release, mixedCPUs, missing, extra, duplicate, link, notExecutable, notELF, truncated
        }

        @Test(arguments: Problem.allCases)
        func rejectsInvalidArchives(_ problem: Problem) async throws {
            await #expect(throws: RuntimeFailure.self) {
                _ = try await Self.fixture(problem: problem)
            }
        }

        private static func fixture(cpu: UInt8 = 183, problem: Problem? = nil) async throws -> LocalRuntimeArchive {
            let files = FileManager.default
            let directory = files.temporaryDirectory.appending(path: UUID().uuidString)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: directory) }
            let version = problem == .release ? "0.1.8\n" : "0.0.0-local.1234\n"
            try Data(version.utf8).write(to: directory.appending(path: "VERSION"))
            for name in ["rxcode", "rxcode-service"] {
                let url = directory.appending(path: name)
                if name == "rxcode-service", problem == .link {
                    try files.createSymbolicLink(atPath: url.path, withDestinationPath: "rxcode")
                    continue
                }
                var elf = [UInt8](repeating: 0, count: 64)
                elf[0...6] = [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1]
                elf[16] = name == "rxcode" ? 3 : 2
                elf[18] = name == "rxcode-service" && problem == .mixedCPUs ? 62 : cpu
                if problem == .notELF { elf[0] = 0 }
                try Data(elf).write(to: url)
                try files.setAttributes([.posixPermissions: problem == .notExecutable ? 0o600 : 0o700], ofItemAtPath: url.path)
            }
            let archive = directory.appending(path: "renamed build.tar.gz")
            var names = ["VERSION", "rxcode", "rxcode-service"]
            if problem == .missing { names.removeLast() }
            if problem == .duplicate { names.append("VERSION") }
            if problem == .extra {
                try Data([1]).write(to: directory.appending(path: "extra"))
                names.append("extra")
            }
            let tar = Process()
            tar.executableURL = URL(filePath: "/usr/bin/tar")
            tar.arguments = ["-czf", archive.path, "-C", directory.path] + names
            tar.environment = ["COPYFILE_DISABLE": "1"]
            try tar.run()
            tar.waitUntilExit()
            try #require(tar.terminationStatus == 0)
            if problem == .truncated { try Data([0x1f, 0x8b]).write(to: archive) }
            return try await LocalRuntimeArchive.read(archive)
        }
    }
#endif
