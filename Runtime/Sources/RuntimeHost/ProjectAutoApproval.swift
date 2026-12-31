import Foundation
import RuntimeProtocol
import RxAgentCore
#if canImport(Glibc)
    import Glibc
#else
    import Darwin
#endif

/// A one-request fallback for project workers when the provider still asks in Auto.
/// Only accept operations whose complete scope is visible in the request.
struct ProjectAutoApproval {
    let root: URL

    func allows(_ request: PermissionRequest, in run: RuntimeRun) -> Bool {
        let input = request.toolInput
        let keys = Set(input.compactMap { $0.value == .null ? nil : $0.key })
        switch request.toolName {
        case "Bash":
            // Unknown options can change the command, its environment or its privileges.
            guard keys.isSubset(of: ["command", "cwd", "description", "timeout", "reason",
                                     "threadId", "turnId", "itemId", "approvalId", "commandActions",
                                     "availableDecisions", "proposedExecpolicyAmendment"]),
                  let command = request.command else { return false }
            if keys.contains("cwd"), input["cwd"]?.stringValue?.utf8.elementsEqual(root.path.utf8) != true { return false }
            return allowsCommand(command)
        case "Edit" where run.submission.provider == .codex:
            // Codex sends the paths on item/started, then requests approval by item ID.
            // A completed, missing or oversized item has no usable input.
            guard keys.isSubset(of: ["threadId", "turnId", "itemId", "reason"]),
                  input["itemId"]?.stringValue == request.id,
                  let tool = run.events.last(where: { $0.tool?.id == request.id })?.tool,
                  tool.name == "Edit", let json = tool.inputJSON,
                  let item = try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)),
                  let changes = item["changes"]?.arrayValue, !changes.isEmpty else { return false }
            return changes.allSatisfy { change in
                guard change.objectValue?.keys.allSatisfy({ ["path", "kind", "diff"].contains($0) }) == true,
                      let kind = change["kind"]?.objectValue,
                      let type = kind["type"]?.stringValue, ["add", "update"].contains(type),
                      kind.allSatisfy({ $0.key == "type" || $0.value == .null }),
                      let path = change["path"]?.stringValue else { return false }
                return contains(path, fileOnly: true)
            }
        case "Read", "Edit", "Write", "MultiEdit":
            guard keys.isSubset(of: ["file_path", "offset", "limit", "pages", "content",
                                     "old_string", "new_string", "replace_all", "edits"]),
                  let path = input["file_path"]?.stringValue, contains(path, fileOnly: true) else { return false }
            guard request.toolName == "MultiEdit" else { return input["edits"] == nil }
            guard let edits = input["edits"]?.arrayValue, !edits.isEmpty, edits.count <= 128 else { return false }
            return edits.allSatisfy { edit in
                guard let fields = edit.objectValue,
                      fields.keys.allSatisfy({ ["file_path", "old_string", "new_string", "replace_all"].contains($0) })
                else { return false }
                guard let other = fields["file_path"] else { return true }
                return other.stringValue.map { contains($0, fileOnly: true) } == true
            }
        default:
            return false
        }
    }

    /// Recognize a small literal shell grammar, including the wrapper in Codex approvals.
    /// Never evaluate shell text or infer safety from the first command in a chain.
    func allowsCommand(_ command: String) -> Bool {
        guard command.utf8.count <= 8192 else { return false }
        var body = command[...]
        let wrapper = #/^(?:/bin/|/usr/bin/)?(?:ba)?sh[ \t]+-l?c[ \t]+/#
        if let match = body.prefixMatch(of: wrapper) {
            let script = body[match.range.upperBound...]
            guard script.count >= 2, let quote = script.first, quote == "'" || quote == "\"",
                  script.last == quote else { return false }
            body = script.dropFirst().dropLast()
            guard !body.contains(quote) else { return false }
        }
        let parts = body.split(separator: #/;|&&|\|\||\|/#, omittingEmptySubsequences: false)
        guard parts.count <= 32 else { return false }
        return parts.allSatisfy { part in
            let words = part.split { $0 == " " || $0 == "\t" }
            guard let name = words.first, words.count <= 128 else { return false }
            var arguments = [Substring]()
            for var word in words.dropFirst() {
                if word.count >= 2, word.first == word.last, word.first == "'" || word.first == "\"" {
                    word = word.dropFirst().dropLast()
                }
                guard word.wholeMatch(of: #/[a-zA-Z0-9_./@%:,+=-]+/#.matchingSemantics(.unicodeScalar)) != nil
                else { return false }
                arguments.append(word)
            }
            return allowsSegment(name, arguments)
        }
    }

    private func allowsSegment(_ command: Substring, _ args: [Substring]) -> Bool {
        switch command {
        case "pwd", "true": return args.isEmpty
        case "git":
            switch args.first {
            case "status":
                return args.dropFirst().allSatisfy {
                    ["-s", "-sb", "-b", "--short", "--branch", "--porcelain", "--porcelain=v1", "--porcelain=v2"].contains($0)
                }
            case "diff":
                return args.dropFirst().allSatisfy {
                    ["--stat", "--name-only", "--name-status", "--cached", "--staged", "--check"].contains($0)
                }
            default: return false
            }
        case "sed":
            guard args.count >= 2, args[0] == "-n", args[1].wholeMatch(of: #/[0-9]+(?:,[0-9]+)?p/#) != nil
            else { return false }
            return args.dropFirst(2).allSatisfy { !$0.hasPrefix("-") && contains(String($0)) }
        case "ls", "cat", "head", "tail", "wc", "rg", "grep":
            var options = true
            return args.allSatisfy { word in
                if !options || !word.hasPrefix("-") { return contains(String(word)) }
                if word == "--" {
                    options = false
                    return true
                }
                switch command {
                case "ls": return word.wholeMatch(of: #/-[aAlh1dtSr]+/#) != nil
                case "cat": return ["-n", "-b"].contains(word)
                case "head", "tail": return word.wholeMatch(of: #/-(?:n|n?[0-9]+)/#) != nil
                case "wc": return word.wholeMatch(of: #/-[lwmc]+/#) != nil
                default:
                    return ["--files", "--line-number", "--fixed-strings", "--no-heading"].contains(word)
                        || word.wholeMatch(of: #/-[niFswlHchv]+/#) != nil
                }
            }
        default: return false
        }
    }

    /// Check each existing component without following links, including dangling
    /// symlinks above a file that the worker is about to create.
    private func contains(_ path: String, fileOnly: Bool = false) -> Bool {
        guard !path.isEmpty, path.utf8.count < 4096, !path.utf8.contains(0) else { return false }
        // Filesystem separators are bytes, even beside Unicode combining marks.
        let prefix = (root.path + "/").utf8
        var relative = path.utf8[...]
        if relative.first == UInt8(ascii: "/") {
            guard relative.starts(with: prefix) else { return false }
            relative = relative.dropFirst(prefix.count)
        }
        let parts = relative.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }.filter { $0 != "." }
        guard parts.count <= 64, parts.allSatisfy({ $0.utf8.first != UInt8(ascii: ".") && !$0.hasPrefix("~") })
        else { return false }
        if parts.isEmpty { return !fileOnly }
        if let name = parts.last?.lowercased(),
           ["id_rsa", "id_ed25519", "credentials.json"].contains(name) || name.hasSuffix(".pem") || name.hasSuffix(".key") {
            return false
        }
        var current = root.path
        for (index, part) in parts.enumerated() {
            current += "/" + part
            var info = stat()
            guard lstat(current, &info) == 0 else { return errno == ENOENT }
            let last = index == parts.count - 1
            if info.st_mode & S_IFMT == S_IFDIR {
                if last && fileOnly { return false }
            } else {
                return last && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
            }
        }
        return true
    }
}
