import UIKit
import XCTest

extension XCTestCase {
    // Sample the margins along the long axis, even when the screenshot stores rotation as metadata.
    @MainActor
    func assertPreviewBackground(_ screenshot: XCUIScreenshot, edgeInset: CGFloat, expectsDark: Bool? = nil) throws {
        let isDark = expectsDark ?? (XCUIDevice.shared.appearance == .dark)
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let sample = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        func brightness(at fraction: CGFloat) throws -> UInt8 {
            let landscape = image.width > image.height
            let x = CGFloat(image.width) * (landscape ? fraction : 0.5)
            let y = CGFloat(image.height) * (landscape ? 0.5 : fraction)
            let patch = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 8, height: 8)))
            sample.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return try XCTUnwrap(sample.data).load(as: UInt8.self)
        }
        XCTAssertGreaterThan(try brightness(at: 0.5), 50, "Expected the preview in the center")
        for edge in [edgeInset, 1 - edgeInset] {
            if isDark {
                XCTAssertLessThan(try brightness(at: edge), 40, "Expected a dark preview background")
            } else {
                XCTAssertGreaterThan(try brightness(at: edge), 230, "Expected a light preview background")
            }
        }
    }
}
