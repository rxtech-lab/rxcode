#if os(macOS)
import Foundation

// MARK: - Registry

/// Shared process-wide registry maintaining one `WorkspaceChangeTracker` actor
/// per canonical workspace root directory.
public actor WorkspaceChangeTrackerRegistry {
    public static let shared = WorkspaceChangeTrackerRegistry()

    private var trackersByCanonicalRoot: [String: WorkspaceChangeTracker] = [:]

    public init() {}

    public func tracker(for rootPath: String) -> WorkspaceChangeTracker? {
        let trimmed = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let canonical = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
        if let existing = trackersByCanonicalRoot[canonical] {
            return existing
        }
        let created = WorkspaceChangeTracker(preferredRootPath: trimmed, canonicalRootPath: canonical)
        trackersByCanonicalRoot[canonical] = created
        return created
    }
}
#endif
