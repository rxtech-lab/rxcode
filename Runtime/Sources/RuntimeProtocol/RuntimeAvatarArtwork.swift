import Foundation

/// A nil look in an existing editor is distinct from a client that does not track avatar changes.
public struct RuntimeAvatarBaseline: Codable, Sendable, Equatable {
    public let look: String?
    public let revision: UUID?

    public init(look: String?, revision: UUID?) {
        self.look = look
        self.revision = revision
    }
}

/// A compact portrait or the same three-column animation sent to paired phones.
/// The host checks the container without decoding any untrusted pixels.
public enum RuntimeAvatarArtwork {
    public static let maximumBytes = 48 * 1024

    public static func accepts(_ png: Data) -> Bool {
        guard (57...maximumBytes).contains(png.count),
              png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]),
              png.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]) else { return false }
        func integer(at offset: Int) -> Int {
            png.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | Int($1) }
        }
        let width = integer(at: 16)
        let height = integer(at: 20)
        guard (1...256).contains(width), (1...256).contains(height),
              width == height || (width.isMultiple(of: 3) && height.isMultiple(of: width / 3)
                && (8...16).contains(height / (width / 3))) else { return false }
        var offset = 33
        var hasPixels = false
        while offset + 12 <= png.count - 12 {
            let size = integer(at: offset)
            let kind = integer(at: offset + 4)
            if kind == 0x49444154 && size > 0 { hasPixels = true } // IDAT
            if kind == 0x6163544C || kind == 0x49484452 { return false } // acTL or another IHDR
            offset += 12 + size
        }
        return hasPixels && offset == png.count - 12
    }
}
