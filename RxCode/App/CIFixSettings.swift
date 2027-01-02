import Foundation
import RxCodeCore

struct CIFixSettings: Equatable {
    enum Automation: String {
        case automatic, confirm
    }

    struct Scope: OptionSet {
        let rawValue: Int
        static let main = Self(rawValue: 1)
        static let anyBranch = Self(rawValue: 2)
        static let openPR = Self(rawValue: 4)
    }

    var enabled = false
    var automation: Automation = .automatic
    var scopes: Scope = .anyBranch

    init() {}

    init(defaults: WorkspaceDefaults) {
        enabled = defaults.bool(for: "enableAutoCIFix", default: false)
        automation = defaults.string(for: "ciFixAutomation").flatMap(Automation.init(rawValue:)) ?? .automatic
        scopes = Scope(rawValue: defaults.int(for: "ciFixScopes", default: Scope.anyBranch.rawValue))
    }

    func save(to defaults: WorkspaceDefaults) {
        defaults.set(enabled, for: "enableAutoCIFix")
        defaults.set(automation.rawValue, for: "ciFixAutomation")
        defaults.set(scopes.rawValue, for: "ciFixScopes")
    }

    mutating func set(_ scope: Scope, selected: Bool) {
        if !selected {
            scopes.remove(scope)
        } else if scope == .anyBranch {
            scopes = .anyBranch
        } else {
            scopes.remove(.anyBranch)
            scopes.insert(scope)
        }
    }

    func action(for status: ProjectCIStatus) -> Automation? {
        guard enabled, status.found, status.overallState == .failure,
              let branch = status.branch, !branch.isEmpty else { return nil }
        guard scopes.contains(.anyBranch)
                || (scopes.contains(.main) && branch == "main")
                || (scopes.contains(.openPR) && status.pullRequestState == .open) else { return nil }
        return automation
    }
}
