import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileGitHubLinks {
    let repository: URL
    let number: Int?
    let isProjectFallback: Bool

    var pullRequests: URL {
        if let number { return repository.appending(path: "pull/\(number)") }
        return repository.appending(path: "pulls")
    }

    init?(repository name: String?, status: ProjectCIStatus?, branch: String? = nil, session: SessionSummary? = nil) {
        guard let name, let root = gitHubWebURL(forOwnerRepo: name),
              parseGitHubOwnerRepo(from: root.absoluteString) == name else { return nil }
        repository = root

        // Extract only a PR number from synced URLs. Always open the linked repository.
        func numberFromURL(_ raw: String?) -> Int? {
            guard let raw, let url = URL(string: raw), url.scheme == "https", url.host == "github.com",
                  url.pathComponents.count == 5,
                  url.path.lowercased().hasPrefix("/\(name.lowercased())/pull/"),
                  let value = Int(url.lastPathComponent), value > 0 else { return nil }
            return value
        }

        if let match = numberFromURL(session?.pullRequestURL) {
            number = match
            isProjectFallback = false
        } else if let status, "\(status.owner)/\(status.repo)".lowercased() == name.lowercased(),
                  branch == nil || status.branch == nil || status.branch == branch {
            number = status.prNumber.flatMap { $0 > 0 ? $0 : nil } ?? numberFromURL(status.prUrl)
            isProjectFallback = session != nil && number != nil
        } else {
            number = nil
            isProjectFallback = false
        }
    }
}

struct MobileGitHubActions: View {
    @Environment(\.openURL) private var openURL
    let repository: String?
    let status: ProjectCIStatus?
    var branch: String? = nil
    var session: SessionSummary? = nil

    var body: some View {
        if let links = MobileGitHubLinks(repository: repository, status: status, branch: branch, session: session) {
            Section {
                Button("Open on GitHub", systemImage: "arrow.up.right.square") {
                    MobileHaptics.buttonTap()
                    openURL(links.repository)
                }
                Button {
                    MobileHaptics.buttonTap()
                    openURL(links.pullRequests)
                } label: {
                    if let number = links.number {
                        if links.isProjectFallback {
                            Label("Open Project PR #\(String(number))", systemImage: "arrow.triangle.pull")
                        } else {
                            Label("Open PR #\(String(number))", systemImage: "arrow.triangle.pull")
                        }
                    } else {
                        Label("Pull Requests", systemImage: "arrow.triangle.pull")
                    }
                }
            }
        }
    }
}
