import Foundation
import RxCodeCore

nonisolated struct LintPolicy: Decodable, Sendable {
    struct Rule: Decodable, Identifiable {
        let id: String
        let schema: JSONValue
    }

    struct Setting: Decodable {
        let enabled: Bool
        let severity: String
        let options: [String: JSONValue]
        let sources: [String: String]
    }

    let revision: String
    let document: [String: JSONValue]
    let effective: [String: Setting]
    let catalog: [Rule]
    let afterTurn: Bool
    let scheme: String
    let sources: [String: String]?
}

nonisolated struct LintPolicySource: Sendable {
    enum Format: String, Sendable {
        case yaml = "YAML"
        case json = "JSON"
    }

    let format: Format
    var text: String
}

nonisolated struct LintRange: Decodable, Sendable {
    struct Position: Decodable, Sendable {
        let line: Int
        let character: Int
    }

    let start: Position
    let end: Position

    /// Go sends zero-based UTF-16 positions with an exclusive end, like NSTextView.
    func selection(in text: NSString) -> NSRange? {
        guard start.line >= 0, end.line >= start.line, start.character >= 0, end.character >= 0 else { return nil }
        var offset = 0
        var lower: Int?
        for line in 0...end.line {
            var next = 0
            var limit = 0
            text.getLineStart(nil, end: &next, contentsEnd: &limit, for: NSRange(location: offset, length: 0))
            if line == start.line {
                guard start.character <= limit - offset else { return nil }
                lower = offset + start.character
            }
            if line == end.line, let lower {
                guard end.character <= limit - offset, offset + end.character >= lower else { return nil }
                return NSRange(location: lower, length: offset + end.character - lower)
            }
            guard next > offset else { return nil }
            offset = next
        }
        return nil
    }
}

nonisolated struct LintFinding: Decodable, Sendable {
    let rule: String
    let path: String
    let message: String
    let severity: String
    let range: LintRange
    let route: [String]?
    let canReviewSplit: Bool?

    // Earlier runners only determined eligibility when asked for a proposal.
    var offersSplit: Bool { rule == "max-folder-files" && canReviewSplit != false }
}

nonisolated struct LintCoverage: Decodable, Sendable {
    let rule: String
    let path: String
    let status: String
    let message: String
    let route: [String]?
    let range: LintRange?
}

nonisolated struct LintReport: Decodable, Sendable {
    let scanId: String
    let exitCode: Int
    let findings: [LintFinding]
    let coverage: [LintCoverage]
    let failure: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scanId = try container.decode(String.self, forKey: .scanId)
        exitCode = try container.decode(Int.self, forKey: .exitCode)
        findings = try container.decodeIfPresent([LintFinding].self, forKey: .findings) ?? []
        coverage = try container.decodeIfPresent([LintCoverage].self, forKey: .coverage) ?? []
        failure = nil
    }

    private enum CodingKeys: CodingKey { case scanId, exitCode, findings, coverage }

    init(interrupted scanId: String, findings: [LintFinding], failure: String) {
        self.scanId = scanId
        self.findings = findings
        self.failure = failure
        exitCode = 2
        coverage = []
    }
}

nonisolated struct LintSplit: Decodable, Sendable {
    struct Move: Decodable {
        let from: String
        let to: String
    }
    struct Edit: Decodable {
        let path: String
        let before: String
        let after: String
    }
    let moves: [Move]
    let edits: [Edit]?
    let revision: String
}

nonisolated struct LintRunnerError: LocalizedError, Sendable {
    let message: String
    var code: Int?
    var errorDescription: String? { message }
}
