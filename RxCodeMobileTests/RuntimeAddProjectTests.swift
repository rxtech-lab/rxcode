import RuntimeProtocol
@testable import RxCodeChatKit
import RxCodeCore
@testable import RxCodeMobile
import SwiftUI
import XCTest

@MainActor
final class RuntimeAddProjectTests: XCTestCase {
    func testEveryBoundProjectCanBeSelectedRegardlessOfType() throws {
        let projects = [
            CloudProject(id: "a", type: "standalone", name: "Design Studio", repositoryFullName: " team/Studio-iOS "),
            CloudProject(id: "b", type: "github", repositoryFullName: "partner/Studio-iOS"),
            CloudProject(id: "c", repositoryFullName: "team/.github"),
            CloudProject(id: "d", type: "standalone"),
            CloudProject(id: "e", repositoryFullName: " "),
            CloudProject(id: "f", repositoryFullName: "user@other.org/secret"),
            CloudProject(id: "g", repositoryFullName: "team/../secret")
        ]
        let choices = projects.compactMap(RuntimeRepository.init)
        XCTAssertEqual(choices.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(choices.filter { $0.matches("design") }.map(\.id), ["a"])
        XCTAssertEqual(choices.filter { $0.matches("PARTNER/") }.map(\.id), ["b"])
        XCTAssertEqual(choices.last?.folder, "repo.github")

        let id = UUID()
        var draft = RuntimeProjectDraft(source: .flowcy)
        XCTAssertNil(draft.command(id: id))
        draft.select(try XCTUnwrap(choices.first))
        guard case .clone(id, "https://github.com/team/Studio-iOS.git", "Studio-iOS", nil, nil, "a") = draft.command(id: id)
        else { return XCTFail("A bound project should need no manual input") }
        draft.flowcyFolder = "custom"
        draft.flowcyBranch = " feature/mobile "
        let signIn = RuntimeGitCredential(username: "dev", password: "fixture")
        guard case .clone(id, "https://github.com/team/Studio-iOS.git", "custom", "feature/mobile", signIn, "a") =
                draft.command(id: id, credential: signIn) else { return XCTFail("Retry lost the selected repository") }
        draft.select(choices[1])
        guard case .clone(id, "https://github.com/partner/Studio-iOS.git", "Studio-iOS", nil, nil, "b") = draft.command(id: id)
        else { return XCTFail("Changing projects must reset the suggested folder and branch") }
    }

    func testManualCloneAndLinkPreserveIndependentFlowcySelection() throws {
        let id = UUID()
        var draft = RuntimeProjectDraft(source: .clone)
        draft.repository = "git@git.example:org/demo.git"
        draft.folder = "  "
        XCTAssertNil(draft.command(id: id))
        draft.folder = "demo"
        draft.branch = "dev"
        draft.source = .flowcy
        draft.select(try XCTUnwrap(RuntimeRepository(.init(id: "a", repositoryFullName: "user/docs"))))
        draft.source = .clone
        guard case .clone(id, "ssh://git@git.example/org/demo.git", "demo", "dev", nil, nil) = draft.command(id: id)
        else { return XCTFail("Expected the manual SSH address") }
        draft.source = .folder
        guard case .link(id, "demo", nil) = draft.command(id: id) else { return XCTFail("Expected a folder link") }
        draft.source = .flowcy
        guard case .clone(id, "https://github.com/user/docs.git", "docs", nil, nil, "a") = draft.command(id: id)
        else { return XCTFail("Expected the selected Flowcy repository") }
    }
}
