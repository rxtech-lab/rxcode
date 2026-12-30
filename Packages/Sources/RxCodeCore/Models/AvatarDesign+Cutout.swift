import CoreGraphics
import CoreImage
import Foundation
import Vision

/// Image models often return an opaque backdrop even when transparency is requested.
/// The studio shows and builds from one isolated character, so the backdrop never reaches the rig.
extension AvatarDesign {
    static func isolate(_ image: CGImage) throws -> CGImage {
        if try Raster(image).hasClearBorder { return image }
        // The simulator has no segmentation model. Flat backdrops still separate by color.
        if let subject = try? subject(in: image) {
            let mask = try Raster(subject)
            if mask.isPlausibleCharacter {
                try mask.refineEdges(from: Raster(image))
                return try mask.image()
            }
        }
        let raster = try Raster(image)
        raster.clearBackdrop()
        guard raster.isPlausibleCharacter else { return image }
        return try raster.image()
    }

    private static func subject(in image: CGImage) throws -> CGImage? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        try handler.perform([request])
        guard let result = request.results?.first, !result.allInstances.isEmpty else { return nil }
        let buffer = try result.generateMaskedImage(ofInstances: result.allInstances, from: handler, croppedToInstancesExtent: false)
        let output = CIImage(cvPixelBuffer: buffer)
        return CIContext().createCGImage(output, from: output.extent, format: .RGBA8,
                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    private struct Raster {
        let context: CGContext
        let width: Int
        let height: Int
        private let pixels: UnsafeMutablePointer<UInt8>

        init(_ image: CGImage) throws {
            width = image.width
            height = image.height
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                              CGBitmapInfo.byteOrder32Big.rawValue),
                  let data = context.data else { throw CocoaError(.fileWriteUnknown) }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            self.context = context
            pixels = data.assumingMemoryBound(to: UInt8.self)
        }

        func image() throws -> CGImage {
            guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            return image
        }

        private var border: [Int] {
            var indices: [Int] = []
            indices.reserveCapacity(2 * (width + height))
            let lastRow = (height - 1) * width
            for x in 0..<width {
                indices.append(x)
                indices.append(lastRow + x)
            }
            for y in 0..<height {
                let row = y * width
                indices.append(row)
                indices.append(row + width - 1)
            }
            return indices
        }

        /// A character may touch one edge, so most of the border decides.
        var hasClearBorder: Bool {
            let edge = border
            return edge.count(where: { pixels[$0 * 4 + 3] < 16 }) * 10 >= edge.count * 7
        }

        /// Reject a mask that lost the character or kept the backdrop.
        var isPlausibleCharacter: Bool {
            let visible = (0..<width * height).count(where: { pixels[$0 * 4 + 3] >= 128 })
            return visible * 50 >= width * height && visible * 20 <= width * height * 19 && hasClearBorder
        }

        private var backdrop: (Int, Int, Int) {
            let edge = border
            func median(_ channel: Int) -> Int { edge.map { Int(pixels[$0 * 4 + channel]) }.sorted()[edge.count / 2] }
            return (median(0), median(1), median(2))
        }

        private func distance(_ i: Int, _ color: (Int, Int, Int)) -> Int {
            let p = i * 4
            return abs(Int(pixels[p]) - color.0) + abs(Int(pixels[p + 1]) - color.1) + abs(Int(pixels[p + 2]) - color.2)
        }

        private func forEachNeighbor(of i: Int, _ action: (Int) -> Void) {
            if i >= width { action(i - width) }
            if i + width < width * height { action(i + width) }
            if i % width != 0 { action(i - 1) }
            if (i + 1) % width != 0 { action(i + 1) }
        }

        /// Segmentation keeps a thin rim of the old backdrop. Peel it back to the outline and
        /// remove the backdrop color that is blended into the remaining edge pixels.
        func refineEdges(from original: Raster) {
            guard original.width == width, original.height == height else { return }
            let backdrop = original.backdrop
            let edge = original.border
            guard edge.count(where: { original.distance($0, backdrop) <= 36 }) * 10 >= edge.count * 9 else { return }
            var clear = (0..<width * height).map { pixels[$0 * 4 + 3] < 128 }
            // Segmentation can punch out a light patch inside the character. Restore an enclosed
            // hole unless it shows the backdrop, such as the gap under a bent arm.
            var seen = [Bool](repeating: false, count: clear.count)
            func region(from starts: [Int]) -> [Int] {
                var found: [Int] = []
                func visit(_ i: Int) {
                    guard clear[i], !seen[i] else { return }
                    seen[i] = true
                    found.append(i)
                }
                starts.forEach(visit)
                var next = 0
                while next < found.count {
                    forEachNeighbor(of: found[next], visit)
                    next += 1
                }
                return found
            }
            _ = region(from: edge)
            for i in clear.indices where clear[i] && !seen[i] {
                let hole = region(from: [i])
                guard hole.count(where: { original.distance($0, backdrop) <= 36 }) * 2 < hole.count else { continue }
                for pixel in hole { clear[pixel] = false }
            }
            var rim = Set<Int>()
            var front = clear.indices.filter { i in
                guard clear[i] else { return false }
                var touches = false
                forEachNeighbor(of: i) { if !clear[$0] { touches = true } }
                return touches
            }
            for _ in 0..<max(4, height / 200) {
                var next: [Int] = []
                for i in front {
                    forEachNeighbor(of: i) { n in
                        guard !clear[n] else { return }
                        if original.distance(n, backdrop) <= 36 {
                            clear[n] = true
                            rim.remove(n)
                            next.append(n)
                        } else { rim.insert(n) }
                    }
                }
                front = next
            }
            let base = [backdrop.0, backdrop.1, backdrop.2]
            for i in clear.indices {
                let p = i * 4
                if clear[i] {
                    for channel in 0..<4 { pixels[p + channel] = 0 }
                    continue
                }
                let alpha = rim.contains(i) ? min(1, max(0.35, Double(original.distance(i, backdrop)) / 240)) : 1
                for channel in 0..<3 {
                    // Premultiplied foreground is the original color minus its backdrop share.
                    let color = Double(original.pixels[p + channel]) - (1 - alpha) * Double(base[channel])
                    pixels[p + channel] = UInt8(min(alpha * 255, max(0, color)))
                }
                pixels[p + 3] = UInt8(alpha * 255)
            }
        }

        /// Erase only the color connected to the border. A matching color inside the drawing survives.
        func clearBackdrop() {
            let backdrop = backdrop
            var stack: [Int] = []
            func visit(_ i: Int) {
                let p = i * 4
                guard pixels[p + 3] > 0, distance(i, backdrop) <= 36 else { return }
                for channel in 0..<4 { pixels[p + channel] = 0 }
                stack.append(i)
            }
            border.forEach(visit)
            while let i = stack.popLast() { forEachNeighbor(of: i, visit) }
        }
    }
}
