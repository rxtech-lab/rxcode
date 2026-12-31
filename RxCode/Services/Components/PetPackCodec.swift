import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One base sheet per page. Closed speech uses the same pixels. The open sheet is
/// a lossless LZFSE-compressed difference in premultiplied, big-endian sRGB RGBA.
nonisolated enum PetPackCodec {
    static let width = 1536, height = 2048
    static let color = CGColorSpace(name: CGColorSpace.sRGB)!
    static let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

    static func pixels(_ url: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == width, image.height == height else { throw CocoaError(.fileReadCorruptFile) }
        var bytes = Data(count: width * height * 4)
        try bytes.withUnsafeMutableBytes { output in
            guard let ctx = CGContext(data: output.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: color, bitmapInfo: layout) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return bytes
    }

    static func difference(_ base: Data, _ other: Data) throws -> Data {
        guard base.count == width * height * 4, base.count == other.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var result = Data(count: base.count)
        result.withUnsafeMutableBytes { out in
            base.withUnsafeBytes { lhs in
                other.withUnsafeBytes { rhs in
                    let a = lhs.bindMemory(to: UInt64.self)
                    let b = rhs.bindMemory(to: UInt64.self)
                    let dest = out.bindMemory(to: UInt64.self)
                    for i in a.indices { dest[i] = a[i] ^ b[i] }
                }
            }
        }
        return result
    }

    /// Called only on an archive whose SHA-256 matches the app's signed catalog.
    static func expand(_ directory: URL, kind: String) throws {
        for page in 1...4 {
            try Task.checkCancellation()
            try autoreleasepool {
                let stem = "pet-\(kind)-\(page)"
                let url = directory.appending(path: stem + ".lzfse")
                let delta = try NSData(contentsOf: url, options: []).decompressed(using: .lzfse) as Data
                let data = try difference(pixels(directory.appending(path: stem + ".png")), delta)
                let output = directory.appending(path: stem + "-open.png")
                guard let provider = CGDataProvider(data: data as CFData),
                      let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: width * 4, space: color, bitmapInfo: CGBitmapInfo(rawValue: layout),
                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                      let writer = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)
                else { throw CocoaError(.fileReadCorruptFile) }
                CGImageDestinationAddImage(writer, image, nil)
                guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}
