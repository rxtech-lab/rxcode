import Foundation
import RxCodeCore

/// Chart.yaml fields shown on a chart's detail page, read from `helm show chart`.
nonisolated struct ChartMetadata: Sendable, Equatable {
    struct Maintainer: Sendable, Equatable, Hashable {
        var name = ""
        var email: String?
        var url: String?
    }

    var description: String?
    var appVersion: String?
    var home: String?
    var icon: String?
    var keywords: [String] = []
    var sources: [String] = []
    var maintainers: [Maintainer] = []

    /// `helm show chart` prints Chart.yaml as Helm re-serialized it: top-level
    /// scalars, string lists and a list of maintainer mappings. Anything else
    /// is ignored.
    init(yaml: String) {
        var key: String?
        var scalar: [String] = []
        var maintainer: Maintainer?

        func finishScalar() {
            guard let key, !scalar.isEmpty else { return }
            let value = HelmValuesYAML.plainText(scalar.joined(separator: " "))
            switch key {
            case "description": description = value
            case "appVersion": appVersion = value
            case "home": home = value
            case "icon": icon = value
            default: break
            }
            scalar = []
        }
        func finishMaintainer() {
            if let maintainer, !maintainer.name.isEmpty { maintainers.append(maintainer) }
            maintainer = nil
        }

        for raw in yaml.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            let indent = line.prefix { $0 == " " }.count
            let content = line.dropFirst(indent)
            guard !content.isEmpty, !content.hasPrefix("#") else { continue }
            if indent == 0, !content.hasPrefix("-"), let colon = content.firstIndex(of: ":") {
                finishScalar()
                finishMaintainer()
                key = String(content[..<colon])
                let value = content[content.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { scalar = [value] }
                continue
            }
            if content.hasPrefix("- ") || content == "-" {
                let item = content.dropFirst().trimmingCharacters(in: .whitespaces)
                switch key {
                case "keywords": keywords.append(HelmValuesYAML.plainText(item))
                case "sources": sources.append(HelmValuesYAML.plainText(item))
                case "maintainers":
                    finishMaintainer()
                    maintainer = Maintainer()
                    assignMaintainerField(item, to: &maintainer)
                default: break
                }
                continue
            }
            if key == "maintainers", maintainer != nil {
                assignMaintainerField(String(content), to: &maintainer)
            } else if indent > 0 {
                // A long scalar folded onto the next lines.
                scalar.append(String(content))
            }
        }
        finishScalar()
        finishMaintainer()
    }

    private func assignMaintainerField(_ text: String, to maintainer: inout Maintainer?) {
        guard let colon = text.firstIndex(of: ":") else { return }
        let field = text[..<colon].trimmingCharacters(in: .whitespaces)
        let value = HelmValuesYAML.plainText(text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        switch field {
        case "name": maintainer?.name = value
        case "email": maintainer?.email = value.isEmpty ? nil : value
        case "url": maintainer?.url = value.isEmpty ? nil : value
        default: break
        }
    }
}

/// Reads and edits scalar values in a Helm values.yaml without a YAML library.
///
/// Edits replace a single line's value and keep its comments and layout, so
/// a form can write into the text a user is also editing. Only block-mapping
/// keys are addressed; sequences, block scalars and anchors are left alone.
nonisolated enum HelmValuesYAML {
    struct Leaf: Equatable {
        let path: [String]
        let line: Int
        /// The line up to the value, including the space after the colon when present.
        let prefix: String
        /// The value without its trailing comment.
        let raw: String
        /// The trailing comment and whitespace, kept on rewrite.
        let suffix: String
        let writable: Bool
    }

    /// Scalar values by key path. A key with nested keys is not a leaf.
    static func leaves(in yaml: String) -> [[String]: Leaf] {
        var result: [[String]: Leaf] = [:]
        var stack: [(indent: Int, key: String)] = []
        // Lines deeper than this indent belong to a sequence or block scalar.
        var skipDeeperThan: Int?
        var skipSequenceAt: Int?

        for (index, line) in lines(of: yaml).enumerated() {
            let indent = line.prefix { $0 == " " }.count
            let content = line.dropFirst(indent).trimmingCharacters(in: .newlines)
            if content.trimmingCharacters(in: .whitespaces).isEmpty || content.hasPrefix("#") { continue }
            if indent == 0, content.hasPrefix("---") || content.hasPrefix("...") {
                stack = []
                skipDeeperThan = nil
                skipSequenceAt = nil
                continue
            }
            if let limit = skipDeeperThan {
                if indent > limit || (indent == skipSequenceAt && content.hasPrefix("-")) { continue }
                skipDeeperThan = nil
                skipSequenceAt = nil
            }
            if content.hasPrefix("- ") || content == "-" {
                let owner = stack.last { $0.indent <= indent }
                if let owner { result[stack.prefix { $0.indent <= owner.indent }.map(\.key)] = nil }
                skipDeeperThan = owner?.indent ?? -1
                skipSequenceAt = owner?.indent
                continue
            }
            guard let parsed = parseKey(line, indent: indent) else { continue }
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            // The parent has children, so it is a mapping rather than a scalar.
            result[stack.map(\.key)] = nil
            let path = stack.map(\.key) + [parsed.key]
            stack.append((indent, parsed.key))
            let raw = parsed.raw
            let opensBlock = raw.hasPrefix("|") || raw.hasPrefix(">")
            if opensBlock {
                skipDeeperThan = indent
                skipSequenceAt = nil
            }
            result[path] = Leaf(path: path, line: index, prefix: parsed.prefix, raw: raw,
                                suffix: parsed.suffix, writable: !opensBlock && isSingleLine(raw))
        }
        return result
    }

    /// Writes `values` (key path → value) into `yaml`. Paths that aren't a
    /// writable scalar in the text are returned as `missing`.
    static func apply(_ values: [[String]: JSONValue], to yaml: String) -> (yaml: String, missing: [[String]: JSONValue]) {
        let leaves = leaves(in: yaml)
        var lines = lines(of: yaml)
        var missing: [[String]: JSONValue] = [:]
        var changed = false
        for (path, value) in values {
            guard let leaf = leaves[path], leaf.writable else {
                missing[path] = value
                continue
            }
            guard !equivalent(leaf.raw, value) else { continue }
            let separator = leaf.raw.isEmpty && !leaf.prefix.hasSuffix(" ") ? " " : ""
            lines[leaf.line] = leaf.prefix + separator + format(value) + leaf.suffix
            changed = true
        }
        return (changed ? lines.joined(separator: "\n") : yaml, missing)
    }

    /// The parsed value at each requested path that the YAML defines.
    static func values(at paths: [[String]], in yaml: String) -> [[String]: JSONValue] {
        let leaves = leaves(in: yaml)
        var result: [[String]: JSONValue] = [:]
        for path in paths {
            if let leaf = leaves[path], leaf.writable { result[path] = parse(leaf.raw) }
        }
        return result
    }

    // MARK: - Scalars

    static func parse(_ raw: String) -> JSONValue {
        let text = raw.trimmingCharacters(in: .whitespaces)
        switch text {
        case "", "~", "null", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        default: break
        }
        if text.hasPrefix("\"") || text.hasPrefix("'") || text.hasPrefix("{") || text.hasPrefix("[") {
            if let data = text.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
                return value
            }
            if text.hasPrefix("'"), text.hasSuffix("'"), text.count >= 2 {
                return .string(String(text.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"))
            }
            if text == "{}" { return .object([:]) }
            if text == "[]" { return .array([]) }
            return .string(text)
        }
        if text.wholeMatch(of: #/[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/#) != nil, let number = Double(text) {
            return .number(number)
        }
        return .string(text)
    }

    /// A YAML scalar for `value`. Strings are always double-quoted so values
    /// such as `yes`, `08` or `a: b` keep their meaning.
    static func format(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let flag): return flag ? "true" : "false"
        case .number(let number):
            if number.rounded() == number, abs(number) < 1e15 { return String(Int64(number)) }
            return String(number)
        case .string, .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        }
    }

    /// Whether `raw` already holds `value`, ignoring quoting and the
    /// difference between an empty string and null.
    static func equivalent(_ raw: String, _ value: JSONValue) -> Bool {
        let current = parse(raw)
        switch (current, value) {
        case (.null, .string("")), (.string(""), .null): return true
        case (.number(let a), .string(let b)): return Double(b) == a
        case (.string(let a), .number(let b)): return Double(a) == b
        default: return current == value
        }
    }

    /// Unquoted text for display, such as a Chart.yaml field.
    static func plainText(_ raw: String) -> String {
        if case .string(let text) = parse(raw) { return text }
        return raw.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Paths

    /// Leaf values of a JSON object by key path. Arrays and empty objects are leaves.
    static func flatten(_ value: JSONValue, prefix: [String] = []) -> [[String]: JSONValue] {
        guard case .object(let properties) = value, !properties.isEmpty || prefix.isEmpty else {
            return prefix.isEmpty ? [:] : [prefix: value]
        }
        var result: [[String]: JSONValue] = [:]
        for (key, child) in properties {
            result.merge(flatten(child, prefix: prefix + [key])) { $1 }
        }
        return result
    }

    /// Rebuilds a nested JSON object from key-path leaves.
    static func nest(_ leaves: [[String]: JSONValue]) -> JSONValue {
        var root: [String: JSONValue] = [:]
        for (path, value) in leaves where !path.isEmpty {
            insert(value, at: path[...], into: &root)
        }
        return .object(root)
    }

    private static func insert(_ value: JSONValue, at path: ArraySlice<String>, into object: inout [String: JSONValue]) {
        guard let key = path.first else { return }
        if path.count == 1 {
            object[key] = value
            return
        }
        var child = object[key]?.objectValue ?? [:]
        insert(value, at: path.dropFirst(), into: &child)
        object[key] = .object(child)
    }

    // MARK: - Lines

    private static func lines(of yaml: String) -> [String] {
        yaml.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private struct ParsedKey {
        let key: String
        let prefix: String
        let raw: String
        let suffix: String
    }

    private static func parseKey(_ line: String, indent: Int) -> ParsedKey? {
        let chars = Array(line)
        var i = indent
        guard i < chars.count else { return nil }
        var key = ""
        if chars[i] == "\"" || chars[i] == "'" {
            let quote = chars[i]
            i += 1
            while i < chars.count, chars[i] != quote {
                key.append(chars[i])
                i += 1
            }
            guard i < chars.count else { return nil }
            i += 1
            guard i < chars.count, chars[i] == ":" else { return nil }
        } else {
            guard !"{[&*!?|>%@`#".contains(chars[i]) else { return nil }
            while i < chars.count {
                if chars[i] == ":", i + 1 == chars.count || chars[i + 1] == " " || chars[i + 1] == "\r" { break }
                if chars[i] == "#", i > indent, chars[i - 1] == " " { return nil }
                key.append(chars[i])
                i += 1
            }
            guard i < chars.count else { return nil }
            key = key.trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { return nil }
        }
        // chars[i] is the colon.
        i += 1
        var valueStart = i
        while valueStart < chars.count, chars[valueStart] == " " { valueStart += 1 }
        // Find a comment: a # after whitespace, outside quotes.
        var end = chars.count
        var quote: Character?
        var j = valueStart
        while j < chars.count {
            let c = chars[j]
            if let open = quote {
                if c == open {
                    if open == "'", j + 1 < chars.count, chars[j + 1] == "'" { j += 2; continue }
                    if open == "\"", j > valueStart, chars[j - 1] == "\\" { j += 1; continue }
                    quote = nil
                }
            } else if j == valueStart, c == "\"" || c == "'" {
                quote = c
            } else if c == "#", j == valueStart || chars[j - 1] == " " {
                end = j
                break
            }
            j += 1
        }
        var valueEnd = end
        while valueEnd > valueStart, chars[valueEnd - 1] == " " || chars[valueEnd - 1] == "\r" { valueEnd -= 1 }
        let prefix = String(chars[..<valueStart])
        let raw = valueEnd > valueStart ? String(chars[valueStart..<valueEnd]) : ""
        let suffix = String(chars[max(valueEnd, valueStart)...])
        return ParsedKey(key: key, prefix: prefix, raw: raw, suffix: suffix)
    }

    private static func isSingleLine(_ raw: String) -> Bool {
        guard let first = raw.first else { return true }
        if "&*!".contains(first) { return false }
        switch first {
        case "\"": return raw.count >= 2 && raw.hasSuffix("\"") && !raw.hasSuffix("\\\"")
        case "'": return raw.count >= 2 && raw.hasSuffix("'")
        case "{": return raw.hasSuffix("}")
        case "[": return raw.hasSuffix("]")
        default: return true
        }
    }
}
