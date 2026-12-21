import Foundation

/// Inspect the selected checkout once, before reserving a port. Package scripts
/// inform detection but are never evaluated or substituted into the shell.
public struct RunLaunchPlan: Sendable {
    public let command: String
    public let preferredPort: Int?
    public let fixedPort: Int?
    public let recognized: Bool
    public let injectsPort: Bool

    private enum Injection: Sendable {
        case none
        case environment(String)
        case argument(String)
        case invalidVariable
    }
    private let injection: Injection
    private let enabled: Bool

    public init(profile: RunProfile, projectPath: String) {
        let routing = profile.routing
        let raw = RunTaskExecutor.mainCommandLines(for: profile, projectPath: projectPath).joined(separator: "\n")
        enabled = routing.mode != .disabled
        guard enabled else {
            command = raw
            preferredPort = nil
            fixedPort = nil
            recognized = false
            injectsPort = false
            injection = .none
            return
        }

        let cwd = RunTaskExecutor.resolveWorkingDirectory(profile.bash.workingDirectory, projectPath: projectPath)
        let script = PackageScript.read(raw, in: cwd)
        command = script?.expanded ?? raw
        let server = Server.inspect(command)
        let usesPlaceholder = command.contains("$RXCODE_PORT") || command.contains("${RXCODE_PORT}")
        fixedPort = server?.explicitPort.flatMap(Int.init)
        recognized = server != nil || usesPlaceholder || routing.mode != .automatic
        preferredPort = server?.explicitPort == nil || usesPlaceholder ? routing.preferredPort ?? server?.port : nil

        switch routing.mode {
        case .environment:
            injection = routing.isValidVariable ? .environment(routing.variable) : .invalidVariable
            injectsPort = routing.isValidVariable && fixedPort == nil
        case .automatic where server?.explicitPort == nil && !usesPlaceholder:
            if let server {
                if let argument = server.argument {
                    injection = .argument(script?.forward(argument) ?? argument)
                } else {
                    injection = .environment("PORT")
                }
                injectsPort = true
            } else {
                injection = .none
                injectsPort = false
            }
        default:
            injection = .none
            injectsPort = usesPlaceholder && fixedPort == nil
        }
    }

    /// The generated prefix runs in the main command's subshell only.
    func applying(port: Int, to lines: [String]) -> [String] {
        guard enabled, !lines.isEmpty else { return lines }
        var prefix = ["export RXCODE_PORT=\(port)"]
        var main = lines
        switch injection {
        case .none:
            break
        case .invalidVariable:
            return ["printf '%s\\n' '[rxcode] Invalid routing variable. Use a name such as PORT in Run Configuration.' >&2", "exit 64"]
        case .environment(let name):
            prefix.append("export \(name)=\(port)")
        case .argument(let argument):
            main[0] += " \(argument)\(port)"
        }
        return prefix + main
    }

    /// Leave compound commands alone. Even when no override is safe, discovery
    /// can still observe the resulting server.
    private static func simpleWords(_ command: String) -> [String] {
        guard command.rangeOfCharacter(from: CharacterSet(charactersIn: ";&|()`\n\r<>#")) == nil else { return [] }
        return ShellCommandClassifier.firstCommandWords(command)
    }

    private struct PackageScript {
        let manager: PackageManager
        let expanded: String
        let arguments: [String]

        func forward(_ argument: String) -> String {
            manager.forwardedArgument(argument, existing: arguments)
        }

        static func read(_ command: String, in directory: String) -> Self? {
            var words = simpleWords(command)
            guard let first = words.first,
                  let manager = PackageManager(rawValue: (first as NSString).lastPathComponent) else { return nil }
            words.removeFirst()
            if words.first == (manager == .deno ? "task" : "run") {
                words.removeFirst()
            } else if manager == .deno || (manager == .npm && words.first != "start") {
                return nil
            }
            guard let name = words.first, !name.hasPrefix("-") else { return nil }
            words.removeFirst()
            let sources = manager == .deno ? [("deno.json", "tasks"), ("deno.jsonc", "tasks"), ("package.json", "scripts")]
                                           : [("package.json", "scripts")]
            for (file, key) in sources {
                let path = URL(fileURLWithPath: directory).appendingPathComponent(file)
                guard let data = try? Data(contentsOf: path),
                      let json = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any],
                      let scripts = json[key] as? [String: Any],
                      let body = scripts[name] as? String else { continue }
                let args = words.first == "--" ? words.dropFirst() : words[...]
                let expanded = ([body] + args.map(RunTaskExecutor.shellEscape)).joined(separator: " ")
                return Self(manager: manager, expanded: expanded, arguments: words)
            }
            return nil
        }
    }

    private struct Server {
        let port: Int
        /// nil means the command reads PORT. An empty prefix is a positional port.
        let argument: String?
        let explicitPort: String?

        static func inspect(_ command: String) -> Self? {
            var words = simpleWords(command)
            if words.first == "npx" || words.first == "bunx" { words.removeFirst() }
            guard let first = words.first else { return nil }
            let executable = (first as NSString).lastPathComponent
            let args = Array(words.dropFirst())
            let subcommand = args.first ?? ""
            let port: Int
            switch executable {
            case "vite" where !["build", "optimize"].contains(subcommand):
                port = subcommand == "preview" ? 4173 : 5173
            case "next" where ["dev", "start"].contains(subcommand):
                port = 3000
            case "nuxt", "nuxi":
                guard ["dev", "preview", "start"].contains(subcommand) else { return nil }
                port = 3000
            case "astro" where ["dev", "preview"].contains(subcommand):
                port = 4321
            case "node":
                guard args.contains(where: {
                    let file = ($0 as NSString).lastPathComponent
                    return ["server", "app", "index", "www"].contains((file as NSString).deletingPathExtension)
                }) else { return nil }
                port = 3000
            case "python", "python3":
                guard args.starts(with: ["-m", "http.server"]) else { return nil }
                return Self(port: 8000, argument: "", explicitPort: pythonPort(args.dropFirst(2)))
            default:
                return nil
            }
            let assigned = command.firstMatch(of: /(?:^|\s)PORT=["']?([^\s"']+)/).map { String($0.1) }
            let value = flagPort(args) ?? assigned
            return Self(port: port, argument: executable == "node" ? nil : "--port ", explicitPort: value)
        }

        private static func flagPort(_ args: [String]) -> String? {
            for (i, arg) in args.enumerated() {
                if arg == "--port" || arg == "-p" { return args.dropFirst(i + 1).first ?? "" }
                if arg.hasPrefix("--port=") { return String(arg.dropFirst(7)) }
                if arg.hasPrefix("-p=") { return String(arg.dropFirst(3)) }
                if arg.wholeMatch(of: /-p[0-9]+/) != nil { return String(arg.dropFirst(2)) }
            }
            return nil
        }

        private static func pythonPort(_ args: ArraySlice<String>) -> String? {
            var iterator = args.makeIterator()
            while let arg = iterator.next() {
                if ["-b", "--bind", "-d", "--directory", "-p", "--protocol"].contains(arg) {
                    _ = iterator.next()
                } else if !arg.hasPrefix("-") {
                    return arg
                }
            }
            return nil
        }
    }
}
