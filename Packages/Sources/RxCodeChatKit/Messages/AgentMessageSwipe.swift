#if os(iOS)
import SwiftUI
import UIKit

/// Reject vertical drags before recognition. Filtering in DragGesture.onChanged
/// is too late for the enclosing collection view to win the first pan.
struct AgentHorizontalPan: UIGestureRecognizerRepresentable {
    let changed: (CGFloat) -> Void
    let ended: (CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > 1.6 * abs(velocity.y)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let width = pan.translation(in: pan.view).x
        switch pan.state {
        case .began, .changed: changed(width)
        case .ended: ended(width)
        case .cancelled, .failed: ended(0)
        default: break
        }
    }
}

struct AgentMessageSwipe: ViewModifier {
    let date: Date
    let outgoing: Bool
    let enabled: Bool
    let reply: (() -> Void)?
    @Environment(\.agentMessageSelection) private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var distance: CGFloat = 0

    private var sign: CGFloat { outgoing ? 1 : -1 }
    private let threshold: CGFloat = 56

    func body(content: Content) -> some View {
        if enabled && selection?.selected == nil {
            content
                .offset(x: reduceMotion ? 0 : sign * min(12, max(distance, -70)))
                .overlay(alignment: outgoing ? .leading : .trailing) {
                    if distance > 0 {
                        Text(date, style: .time)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                            .opacity(min(1, distance / threshold))
                            .accessibilityIdentifier("agent-sent-time")
                    }
                }
                .background(alignment: outgoing ? .trailing : .leading) {
                    if distance < 0 {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .foregroundStyle(.tint)
                            .opacity(min(1, -distance / threshold))
                            .accessibilityHidden(true)
                    }
                }
                .gesture(AgentHorizontalPan { width in
                    let next = max(reply == nil ? 0 : -80, min(80, sign * width))
                    if abs(distance) < threshold && abs(next) >= threshold {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    distance = next
                } ended: { width in
                    if sign * width <= -threshold { reply?() }
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.24)) { distance = 0 }
                })
                .accessibilityHint(Text("Sent \(date, style: .time)", bundle: .module))
        } else {
            content
        }
    }
}
#endif
