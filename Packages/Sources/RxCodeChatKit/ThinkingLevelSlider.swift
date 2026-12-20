import RxCodeCore
import SwiftUI

public extension Color {
    static func thinkingAccent(index: Int?, count: Int) -> Color {
        guard let index else { return .secondary }
        let fraction = Double(index) / Double(max(1, count - 1))
        return Color.blue.mix(with: .indigo, by: min(1, fraction * 2))
            .mix(with: .purple, by: max(0, fraction - 0.5))
    }
}

/// The label follows the drag preview. Only releasing a stop commits a change.
public struct ThinkingLevelSlider<Header: View>: View {
    private let levels: [ReasoningLevel]
    @Binding private var selection: String?
    private let settingsEffort: String?
    private let defaultTitle: String
    private let header: (String, Color) -> Header

    public init(levels: [ReasoningLevel], selection: Binding<String?>, settingsEffort: String?,
                defaultTitle: String, @ViewBuilder header: @escaping (String, Color) -> Header) {
        self.levels = levels
        _selection = selection
        self.settingsEffort = settingsEffort
        self.defaultTitle = defaultTitle
        self.header = header
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var preview: Int?
    @FocusState private var sliderFocused: Bool

    private var currentIndex: Int? {
        levels.firstIndex { $0.id == (selection ?? settingsEffort) }
    }

    private var tint: Color { .thinkingAccent(index: preview ?? currentIndex, count: levels.count) }

    private var displayedLevel: ReasoningLevel? {
        if let preview, levels.indices.contains(preview) { return levels[preview] }
        return levels.first { $0.id == selection }
    }

    private var title: String { displayedLevel?.displayName ?? defaultTitle }

    public var body: some View {
        VStack(spacing: 10) {
            header(title, tint)

            if levels.count > 1 {
                slider
            } else if let only = levels.first {
                Button("Use \(only.displayName)") { selection = only.id }
                    .disabled(selection == only.id)
            }
        }
    }

    // Preview while dragging. Only the final stop writes a project preference.
    private var slider: some View {
        let last = levels.count - 1
        let active = preview ?? currentIndex
        let index = active ?? last / 2
        #if os(iOS)
        let thumb: CGFloat = 32
        #else
        let thumb: CGFloat = 26
        #endif
        return GeometryReader { geometry in
            let travel = max(1, geometry.size.width - thumb)
            let offset = travel * CGFloat(index) / CGFloat(last)
            let stop = { (x: CGFloat) in
                min(last, max(0, Int(((x - thumb / 2) / travel * CGFloat(last)).rounded())))
            }
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.14))
                if let active {
                    Group {
                        if active == last {
                            MaximumThinkingTrack()
                        } else {
                            tint
                        }
                    }
                    .frame(width: offset + thumb)
                    .clipShape(Capsule())
                }
                ForEach(levels.indices, id: \.self) { i in
                    Circle()
                        .fill(i < (active ?? 0) ? Color.white.opacity(0.65) : Color.secondary.opacity(0.6))
                        .frame(width: 4)
                        .offset(x: (thumb - 4) / 2 + travel * CGFloat(i) / CGFloat(last))
                }
                Circle()
                    .fill(.white)
                    .overlay {
                        if sliderFocused {
                            Circle().stroke(tint.opacity(0.65), lineWidth: 2)
                        }
                    }
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                    .frame(width: thumb, height: thumb)
                    .offset(x: offset)
            }
            .frame(height: thumb)
            .animation(reduceMotion ? nil : .snappy(duration: 0.16 + 0.1 * Double(index) / Double(last)), value: active)
            #if os(iOS)
            .frame(height: 44)
            .sensoryFeedback(.selection, trigger: active)
            #endif
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($preview) { value, state, _ in state = stop(value.location.x) }
                .onEnded { value in
                    sliderFocused = true
                    selection = levels[stop(value.location.x)].id
                })
        }
        #if os(iOS)
        .frame(height: 44)
        #else
        .frame(height: thumb)
        .focusable()
        .focusEffectDisabled()
        .focused($sliderFocused)
        .onAppear { sliderFocused = true }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            let next = min(last, max(0, index + (key.key == .leftArrow ? -1 : 1)))
            selection = levels[next].id
            return .handled
        }
        #endif
        .help(displayedLevel?.levelDescription ?? title)
        .accessibilityRepresentation {
            Slider(value: Binding(
                get: { Double(index) },
                set: { selection = levels[min(last, max(0, Int($0.rounded())))].id }
            ), in: 0...Double(last), step: 1) { Text("Thinking level") }
            .accessibilityValue(title)
            .accessibilityIdentifier("composer-effort-slider")
        }
    }
}

/// Only the highest stop runs a timeline. All other stops use a solid tint.
private struct MaximumThinkingTrack: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let time = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            let crest = 0.52 + 0.22 * sin(time * 1.5)
            LinearGradient(stops: [
                .init(color: .blue, location: 0),
                .init(color: .indigo, location: crest - 0.20),
                .init(color: Color(red: 0.68, green: 0.47, blue: 1), location: crest),
                .init(color: Color(red: 0.50, green: 0.32, blue: 1), location: 1)
            ], startPoint: .leading, endPoint: .trailing)
            .overlay {
                Canvas { context, size in
                    for i in 0..<16 {
                        let phase = Double(i) * 2.4
                        let x = size.width * (Double(i) + 0.5 + 0.3 * sin(time + phase)) / 16
                        let y = size.height * (0.5 + 0.28 * cos(phase + time * 0.7))
                        let radius = 0.9 + 0.4 * sin(time * 2 + phase)
                        let dot = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                        context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.55)))
                    }
                }
            }
        }
    }
}
