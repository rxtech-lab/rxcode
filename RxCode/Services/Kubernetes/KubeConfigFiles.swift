import Foundation

/// Keep credentials in their original files. A first, app-owned kubeconfig
/// receives current-context writes so an imported name never breaks the CLI.
nonisolated enum KubeConfigFiles {
    private static let key = "kubernetes.linkedKubeconfigPaths"
    private static var selection: URL {
        URL.applicationSupportDirectory.appending(path: "RxCode/Kubernetes/current-context")
    }

    static var paths: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func apply(to environment: inout [String: String], linked: [String] = paths) {
        guard !linked.isEmpty else { return }
        let original = environment["KUBECONFIG"] ?? ""
        let primary = original.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".kube/config").path : original
        environment["KUBECONFIG"] = ([selection.path, primary] + linked).joined(separator: ":")
    }

    struct Preview: Equatable, Sendable {
        let url: URL
        let contexts: [String]
        fileprivate let revision: FileRevision
    }

    /// Context names can stay the same when the file is replaced or its server changes.
    /// Compare file metadata without copying credentials into the preview.
    fileprivate struct FileRevision: Equatable, Sendable {
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date else {
                throw Failure("Choose a local kubeconfig file.")
            }
            self.inode = inode.uint64Value
            self.size = size.uint64Value
            self.modified = modified
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    // Only names and references are needed. Never ask kubectl to serialize auth data.
    private static let query = #"jsonpath={range .contexts[*]}{"c"}{.name}{"\u0000"}{.context.cluster}{"\u0000"}{.context.user}{"\u0000"}{end}{range .clusters[*]}{"s"}{.name}{"\u0000"}{end}{range .users[*]}{"u"}{.name}{"\u0000"}{end}"#

    private struct Names {
        var contexts: Set<String> = []
        var clusters: Set<String> = []
        var users: Set<String> = []
        var referencedClusters: Set<String> = []
        var referencedUsers: Set<String> = []

        init(_ output: String) throws {
            var fields = output.split(separator: "\0", omittingEmptySubsequences: false).dropLast().makeIterator()
            let invalid = Failure("Could not read kubeconfig names.")
            guard output.isEmpty || output.last == "\0" else { throw invalid }
            while let field = fields.next() {
                let name = String(field.dropFirst())
                guard !name.isEmpty else { throw invalid }
                switch field.first {
                case "c":
                    guard let cluster = fields.next(), let user = fields.next() else { throw invalid }
                    contexts.insert(name)
                    referencedClusters.insert(String(cluster))
                    if !user.isEmpty { referencedUsers.insert(String(user)) }
                case "s": clusters.insert(name)
                case "u": users.insert(name)
                default: throw invalid
                }
            }
        }
    }

    @concurrent
    static func preview(_ url: URL, run: Kubectl.Run = { try await Kubectl.execute($0) }) async throws -> Preview {
        guard url.isFileURL, !url.path.contains(":"), !url.path.contains("\0") else {
            throw Failure("Choose a local kubeconfig file without a colon in its path.")
        }
        let revision = try FileRevision(url)
        let candidate = try await Names(run(["config", "view", "--kubeconfig=\(url.path)", "-o", query]))
        guard !candidate.contexts.isEmpty, candidate.referencedClusters.isSubset(of: candidate.clusters),
              candidate.referencedUsers.isSubset(of: candidate.users) else {
            throw Failure("Choose a kubeconfig containing contexts and their referenced clusters and users.")
        }
        let existing = try await Names(run(["config", "view", "-o", query]))
        // client-go keeps the first object for each name. Reject collisions rather
        // than letting a new context silently use another server or credentials.
        guard candidate.contexts.isDisjoint(with: existing.contexts),
              candidate.clusters.isDisjoint(with: existing.clusters.union(existing.referencedClusters)),
              candidate.users.isDisjoint(with: existing.users.union(existing.referencedUsers)) else {
            throw Failure("A context, cluster or user name is already in use. Choose another file or rename the conflicting entries.")
        }
        guard revision == (try FileRevision(url)) else {
            throw Failure("The kubeconfig changed. Select the file again.")
        }
        return Preview(url: url, contexts: candidate.contexts.sorted(), revision: revision)
    }

    @concurrent
    static func link(_ file: Preview, selecting context: String) async throws {
        guard file.contexts.contains(context), try await preview(file.url) == file else {
            throw Failure("The kubeconfig changed. Select the file again.")
        }
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(["apiVersion": "v1", "kind": "Config", "current-context": context])
        try FileManager.default.createDirectory(at: selection.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: selection, options: .atomic)
        UserDefaults.standard.set(paths + [file.url.path], forKey: key)
    }

    static func unlink(_ path: String) {
        UserDefaults.standard.set(paths.filter { $0 != path }, forKey: key)
    }
}
