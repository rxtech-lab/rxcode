import CoreGraphics
import Foundation
import ImageIO
import RxCodeCore
import Testing
import UniformTypeIdentifiers

struct AvatarDesignCutoutTests {
    private func artwork(backdrop: CGColor?) throws -> Data {
        let context = try canvas(width: 300, height: 400)
        if let backdrop {
            context.setFillColor(backdrop)
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
        }
        context.setFillColor(CGColor(srgbRed: 0.9, green: 0.45, blue: 0.1, alpha: 1))
        context.fillEllipse(in: CGRect(x: 75, y: 60, width: 150, height: 160))
        context.fillEllipse(in: CGRect(x: 60, y: 180, width: 180, height: 170))
        // Light fur next to a light backdrop must remain part of the character.
        context.setFillColor(CGColor(srgbRed: 0.99, green: 0.95, blue: 0.84, alpha: 1))
        context.fillEllipse(in: CGRect(x: 120, y: 100, width: 60, height: 60))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func canvas(width: Int, height: Int) throws -> CGContext {
        try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
    }

    /// Samples RGBA at a position given as a fraction from the top left.
    private func pixel(_ data: Data, x: Double, y: Double) throws -> [Int] {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try canvas(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let offset = (Int(y * Double(image.height - 1)) * image.width + Int(x * Double(image.width - 1))) * 4
        return (0..<4).map { Int(bytes[offset + $0]) }
    }

    @Test("An opaque backdrop becomes transparent in the preview while light artwork survives")
    func removesBackdrop() throws {
        let raw = try artwork(backdrop: CGColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1))
        #expect(try pixel(raw, x: 0, y: 0)[3] == 255)
        let cutout = try AvatarDesign.cutout(raw)
        for image in [cutout, try AvatarDesign.preview(cutout)] {
            for (x, y) in [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0), (0.06, 0.5)] {
                #expect(try pixel(image, x: x, y: y)[3] == 0)
            }
            #expect(try pixel(image, x: 0.5, y: 0.35)[3] == 255)
            #expect(try pixel(image, x: 0.5, y: 0.675)[3] == 255)
        }
    }

    @Test("Artwork that is already transparent keeps its pixels")
    func keepsTransparency() throws {
        let raw = try artwork(backdrop: nil)
        let cutout = try AvatarDesign.cutout(raw)
        for (x, y) in [(0.0, 0.0), (0.5, 0.35), (0.5, 0.675)] {
            #expect(try pixel(cutout, x: x, y: y) == pixel(raw, x: x, y: y))
        }
    }

    @Test("The rig still receives a flat opaque canvas")
    func flattensForRig() throws {
        let flat = try AvatarDesign.frontView(AvatarDesign.cutout(artwork(backdrop: CGColor(gray: 1, alpha: 1))))
        let corner = try pixel(flat, x: 0, y: 0)
        #expect(corner[3] == 255)
        #expect(corner[0...2].allSatisfy { abs($0 - 238) <= 3 })
    }
}
