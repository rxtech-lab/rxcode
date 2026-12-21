import SwiftUI

/// Overlay the visible viewport or the fitted image itself, excluding its
/// letterbox margins. Give each marked frame its own view identity.
public struct AgentBrowserMarkerView: View {
    let marker: BrowserMarker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var expired = false

    public init(_ marker: BrowserMarker) {
        self.marker = marker
    }

    private var symbol: String {
        switch marker.kind {
        case .click: "cursorarrow"
        case .scrollUp: "arrow.up"
        case .scrollDown: "arrow.down"
        case .scrollLeft: "arrow.left"
        case .scrollRight: "arrow.right"
        }
    }

    public var body: some View {
        GeometryReader { bounds in
            if !expired, (0...1).contains(marker.x), (0...1).contains(marker.y) {
                let x = bounds.size.width * marker.x
                let y = bounds.size.height * marker.y
                let left = x + 85 > bounds.size.width
                let above = y + 40 > bounds.size.height
                ZStack {
                    if marker.kind == .click {
                        Circle().stroke(.blue, lineWidth: 3)
                            .frame(width: 24, height: 24)
                            .scaleEffect(expanded ? 2 : 0.6)
                            .opacity(expanded ? 0 : 1)
                    }
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 25, height: 25)
                        .background(.blue, in: Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 1.5))
                }
                .shadow(color: .black.opacity(0.25), radius: 3)
                .position(x: x, y: y)
                Text("Agent", bundle: .module)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.blue, in: Capsule())
                    .fixedSize()
                    .position(x: x + (left ? -39 : 39), y: y + (above ? -20 : 20))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            if !reduceMotion {
                withAnimation(.easeOut(duration: 0.65)) { expanded = true }
            }
            try? await Task.sleep(for: .milliseconds(1200))
            expired = true
        }
    }
}
