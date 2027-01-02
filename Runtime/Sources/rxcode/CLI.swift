import Foundation
import RuntimeHost
import RuntimeProtocol

#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

private struct Input: Decodable, Sendable {
    let id: UInt64
    let envelope: RuntimeEnvelope?
    let admin: [String]?
    let downloadURL: String?
    let rangesOnly: Bool?
}

private struct ResultFrame: Encodable {
    let id: UInt64
    var envelope: RuntimeEnvelope?
    var result: RuntimeReply?
    var value: String?
    var error: String?
    var offerDownload: Bool?
}

private actor Worker {
    let runtime: Runtime
    init(_ runtime: Runtime) { self.runtime = runtime }
    func handle(_ input: Input) async {
        var reply = ResultFrame(id: input.id)
        do {
            if let envelope = input.envelope {
                let result = try await runtime.respond(
                    to: envelope, downloadURL: input.downloadURL, rangesOnly: input.rangesOnly == true)
                reply.envelope = result.envelope
                if result.offerDownload { reply.offerDownload = true }
            } else if let args = input.admin {
                let invalid = RuntimeFailure("Invalid command")
                switch args.first {
                case "pause":
                    try await runtime.pause(scheduled: args.last == "scheduled")
                    reply.value = "idle"
                case "resume": await runtime.resume()
                case "status": reply.result = try await runtime.execute(.status)
                case "devices": reply.result = try await runtime.execute(.devices)
                case "share" where args.count == 2, "unshare" where args.count == 2:
                    guard let port = UInt16(args[1]) else { throw invalid }
                    try await runtime.share(port, enabled: args[0] == "share")
                    reply.value =
                        args[0] == "share"
                        ? "Shared for one hour with preview-authorized devices" : "Preview closed"
                case "grant" where args.count == 3:
                    let list = args[2].components(separatedBy: ",")
                    let flags = list.compactMap(RuntimePermission.init(rawValue:))
                    guard flags.count == list.count else { throw invalid }
                    reply.result = try await runtime.execute(.grant(args[1], Set(flags)))
                case "skills", "mcp":
                    var resources = try await runtime.execute(.resources)
                    resources.resources = resources.resources?.filter {
                        $0.kind.rawValue == (args[0] == "skills" ? "skill" : "mcp")
                    }
                    reply.result = resources
                case "agents": reply.result = try await runtime.execute(.agents)
                case "runs": reply.result = try await runtime.execute(.runs)
                case "identity": reply.value = runtime.identity.id
                case "unpair" where args.count == 2:
                    reply.result = try await runtime.execute(.revoke(args[1]))
                case "bootstrap" where args.count == 3:
                    guard let id = UUID(uuidString: args[2]) else { throw invalid }
                    reply.value = try await runtime.bootstrap(args[1], setup: id)
                case "pair" where args.count == 3:
                    let invitation = try await runtime.invite(
                        direct: args[1].isEmpty ? nil : URL(string: args[1]),
                        relay: args[2].isEmpty ? nil : URL(string: args[2]))
                    reply.value = try invitation.id.uuidString + " " + invitation.link()
                case "pending" where args.count == 2:
                    guard let id = UUID(uuidString: args[1]) else { throw invalid }
                    reply.value = await runtime.pending(id) ?? ""
                case "confirm" where args.count == 3:
                    guard let id = UUID(uuidString: args[1]) else { throw invalid }
                    try await runtime.confirm(id, code: args[2], permissions: RuntimePermission.invited)
                    reply.value = "Paired"
                default: throw invalid
                }
            }
        } catch { reply.error = (error as? RuntimeFailure)?.message ?? "Request failed" }
        if let bytes = try? JSONEncoder().encode(reply) {
            try? FileHandle.standardOutput.write(contentsOf: bytes + Data([10]))
        }
    }
}

@main struct CLI {
    static func main() async throws {
        umask(0o077)
        signal(SIGPIPE, SIG_IGN)
        let args = Array(CommandLine.arguments.dropFirst())
        // argv[0] can be a bare command. Never look for the adapter in the caller's workspace.
        #if os(Linux)
            let executable = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
            let bin = URL(fileURLWithPath: executable).deletingLastPathComponent()
        #else
            guard let executable = Bundle.main.executableURL else { exit(1) }
            let bin = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        #endif
        let version =
            (try? String(contentsOf: bin.appendingPathComponent("VERSION"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "dev"
        switch args.first {
        case "verify-package":
            guard args.count == 3 else { exit(1) }
            let stage = URL(fileURLWithPath: args[1])
            for arch in ["arm64", "x86_64"] {
                let release = try RuntimeDistribution(
                    manifest: Data(contentsOf: stage.appendingPathComponent("runtime-manifest.json")),
                    signature: Data(contentsOf: stage.appendingPathComponent("runtime-manifest.json.sig")),
                    architecture: arch, channel: args[2])
                let archive = stage.appendingPathComponent(release.artifact.url.lastPathComponent)
                try release.artifact.validate(Data(contentsOf: archive))
            }
        case "verify-release":
            guard args.count == 2 || args.count == 3 else { exit(1) }
            let stage = URL(fileURLWithPath: args[1])
            #if arch(arm64)
                let arch = "arm64"
            #else
                let arch = "x86_64"
            #endif
            let release = try RuntimeDistribution(
                manifest: Data(contentsOf: stage.appendingPathComponent("runtime-manifest.json")),
                signature: Data(contentsOf: stage.appendingPathComponent("runtime-manifest.json.sig")),
                architecture: arch, channel: "stable", current: version)
            if args.count == 3 {
                try release.artifact.validate(Data(contentsOf: URL(fileURLWithPath: args[2])))
            }
            print(release.version)
            print(release.artifact.url.absoluteString)
        case "self-check":
            let a = RuntimeIdentity()
            let b = RuntimeIdentity()
            let request = try a.seal(RuntimeCommand.status, to: b.id, request: UUID())
            _ = try b.open(request, as: RuntimeCommand.self)
            print("RxCode \(version) ready")
        case "worker":
            guard args.count == 2 else { throw RuntimeFailure("Missing data directory") }
            let worker = try Worker(Runtime(
                root: URL(fileURLWithPath: args[1]), version: version,
                terminalAdapter: bin.appendingPathComponent("rxcode-service")))
            Task {
                await worker.runtime.removeLeftovers()
                while !Task.isCancelled {
                    do { try await worker.runtime.runAutomations() }
                    catch { FileHandle.standardError.write(Data("Could not persist agent automation state.\n".utf8)) }
                    try? await Task.sleep(for: .seconds(15))
                }
            }
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(Int.random(in: 60...300)))
                    try? await worker.runtime.automaticCheck()
                }
            }
            Task {
                while !Task.isCancelled {
                    await worker.runtime.pollWhatsApp()
                    try? await Task.sleep(for: .seconds(15))
                }
            }
            // Keep stdin off the cooperative executor.
            await withCheckedContinuation { (end: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    while let line = readLine() {
                        if let frame = try? JSONDecoder().decode(Input.self, from: Data(line.utf8)) {
                            Task { await worker.handle(frame) }
                        }
                    }
                    end.resume()
                }
            }
        case "help", "--help", nil:
            print(
                "rxcode install | start | stop | restart | serve | status | pair | devices | unpair KEY | grant KEY FLAGS | agents | share PORT | unshare PORT | skills | mcp | runs | logs | update [--from-archive PATH] | doctor | self-check"
            )
        default:
            let adapter = bin.appendingPathComponent("rxcode-service").path
            let argv = ([adapter] + args).map { strdup($0) } + [nil]
            argv.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress { _ = execv(adapter, base) }
            }
            FileHandle.standardError.write(Data("Install rxcode-service alongside rxcode.\n".utf8))
            exit(1)
        }
    }
}
