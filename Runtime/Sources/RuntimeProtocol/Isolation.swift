import Foundation

/// Whether agents run in their own Docker containers on this runtime.
public struct RuntimeIsolation: Codable, Sendable, Equatable {
    public enum Docker: String, Codable, Sendable {
        case ready
        /// No `docker` command on the service's PATH.
        case missing
        /// Installed, but stopped or closed to this Linux user.
        case unreachable
    }

    /// Has Git, Python and build tools besides the Node.js that most clients need.
    public static let defaultImage = "node:22-bookworm"

    public var enabled: Bool
    public var image: String
    /// Nil until the runtime has checked.
    public var docker: Docker?

    public init(enabled: Bool = true, image: String = defaultImage, docker: Docker? = nil) {
        self.enabled = enabled
        self.image = image
        self.docker = docker
    }

    /// Jobs are refused in this state. They never fall back to running without a container.
    public var blocksJobs: Bool { enabled && (docker == .missing || docker == .unreachable) }

    public static func isValid(image: String) -> Bool {
        image.range(of: #"\A[a-zA-Z0-9][a-zA-Z0-9._/:@-]{0,254}\z"#, options: .regularExpression) != nil
    }
}
