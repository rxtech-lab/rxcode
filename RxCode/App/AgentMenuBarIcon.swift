import AppKit

enum AgentMenuBarBadgeFormatter {
    static func text(for count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : "\(count)"
    }
}

@MainActor
enum AgentMenuBarIconRenderer {
    /// Template mascot cloud icon with happy `^ ^` eyes (adapts natively to
    /// macOS light and dark menu bars).
    static func makeTemplateIcon() -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()

            // Fluffy cloud outline built from smooth tangent arcs.
            let cloud = NSBezierPath()
            cloud.lineWidth = 1.65
            cloud.lineJoinStyle = .round
            cloud.lineCapStyle = .round

            // Bottom-left lobe -> top-left -> top-center -> top-right -> right -> bottom-right -> bottom
            cloud.move(to: NSPoint(x: 6.0, y: 3.8))
            cloud.curve(to: NSPoint(x: 2.3, y: 8.6),
                        controlPoint1: NSPoint(x: 3.1, y: 3.8),
                        controlPoint2: NSPoint(x: 1.6, y: 6.2))
            cloud.curve(to: NSPoint(x: 5.5, y: 13.0),
                        controlPoint1: NSPoint(x: 1.8, y: 11.1),
                        controlPoint2: NSPoint(x: 3.4, y: 13.0))
            cloud.curve(to: NSPoint(x: 11.4, y: 15.1),
                        controlPoint1: NSPoint(x: 6.3, y: 15.3),
                        controlPoint2: NSPoint(x: 9.8, y: 16.0))
            cloud.curve(to: NSPoint(x: 16.0, y: 12.6),
                        controlPoint1: NSPoint(x: 13.7, y: 15.1),
                        controlPoint2: NSPoint(x: 15.9, y: 14.2))
            cloud.curve(to: NSPoint(x: 17.5, y: 7.4),
                        controlPoint1: NSPoint(x: 18.2, y: 11.5),
                        controlPoint2: NSPoint(x: 18.6, y: 8.8))
            cloud.curve(to: NSPoint(x: 13.6, y: 3.6),
                        controlPoint1: NSPoint(x: 17.4, y: 4.8),
                        controlPoint2: NSPoint(x: 15.7, y: 3.5))
            cloud.curve(to: NSPoint(x: 6.0, y: 3.8),
                        controlPoint1: NSPoint(x: 11.4, y: 2.3),
                        controlPoint2: NSPoint(x: 8.0, y: 2.5))
            cloud.close()
            cloud.stroke()

            // Left happy `^` eye
            let leftEye = NSBezierPath()
            leftEye.lineWidth = 1.55
            leftEye.lineCapStyle = .round
            leftEye.lineJoinStyle = .round
            leftEye.move(to: NSPoint(x: 6.6, y: 9.2))
            leftEye.line(to: NSPoint(x: 7.9, y: 10.6))
            leftEye.line(to: NSPoint(x: 9.1, y: 9.4))
            leftEye.stroke()

            // Right happy `^` eye
            let rightEye = NSBezierPath()
            rightEye.lineWidth = 1.55
            rightEye.lineCapStyle = .round
            rightEye.lineJoinStyle = .round
            rightEye.move(to: NSPoint(x: 11.0, y: 9.8))
            rightEye.line(to: NSPoint(x: 12.4, y: 11.3))
            rightEye.line(to: NSPoint(x: 13.7, y: 10.0))
            rightEye.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Draw the count directly. Even a hidden NSTextField makes AppKit continuously
/// refresh the status item's snapshots on macOS 27.
@MainActor
final class AgentMenuBarBadgeView: NSView {
    private var label: NSAttributedString?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setCount(_ count: Int) {
        let text = AgentMenuBarBadgeFormatter.text(for: count)
        guard text != label?.string else { return }
        guard let text else {
            label = nil
            isHidden = true
            return
        }

        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .bold),
            .foregroundColor: NSColor.white
        ])
        self.label = label
        let height: CGFloat = 12.5
        let horizontalPadding: CGFloat = text.count == 1 ? 3 : 4
        let width = max(height, ceil(label.size().width) + horizontalPadding * 2)
        frame.size = NSSize(width: width, height: height)
        isHidden = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let label else { return }
        let rect = bounds.insetBy(dx: 0.25, dy: 0.25)
        let pill = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSColor.systemRed.setFill()
        pill.fill()
        NSColor.black.withAlphaComponent(0.18).setStroke()
        pill.lineWidth = 0.5
        pill.stroke()

        let size = label.size()
        label.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2 - 0.3))
    }
}
