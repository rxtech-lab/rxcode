import Foundation

/// The point in the visible viewport, measured from its top left.
public struct BrowserMarker: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case click, scrollUp, scrollDown, scrollLeft, scrollRight
    }

    public let x: Double
    public let y: Double
    public let kind: Kind

    public init(x: Double, y: Double, kind: Kind) {
        self.x = x
        self.y = y
        self.kind = kind
    }
}
