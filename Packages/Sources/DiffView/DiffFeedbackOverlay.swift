import SwiftUI
import RxCodeCore

public extension DiffView {
    /// Only offer feedback when the host has a queue for the displayed file.
    struct Feedback {
        let filePath: String
        let onQueue: @MainActor (String) -> Bool

        /// Return false if the originating conversation is no longer available.
        public init(filePath: String, onQueue: @escaping @MainActor (String) -> Bool) {
            self.filePath = filePath
            self.onQueue = onQueue
        }
    }
}

/// Resolve the actual row heights, including wrapped code, in the viewport.
struct DiffRowBounds: PreferenceKey {
    static let defaultValue: [Int: Anchor<CGRect>] = [:]

    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct DiffFeedbackOverlay: View {
    let lines: [DiffLine]
    let feedback: DiffView.Feedback
    let gutterWidth: CGFloat
    let frames: [Int: CGRect]

    @Namespace private var viewport
    @GestureState private var drag: DiffFeedbackSelection?
    @State private var hovered: Int?
    @State private var selection: DiffFeedbackSelection?
    @State private var queued = false

    var body: some View {
        let active = selection ?? drag
        let marker = active?.range.lowerBound ?? hovered
        ZStack(alignment: .topLeading) {
            ForEach(frames.keys.sorted(), id: \.self) { index in
                if lines.indices.contains(index), let frame = frames[index],
                   lines[index].kind != .hunk, lines[index].kind != .meta {
                    if active?.range.contains(index) == true {
                        ClaudeTheme.accent.opacity(0.15)
                            .overlay(alignment: .leading) { ClaudeTheme.accent.frame(width: 3) }
                            .frame(height: frame.height)
                            .offset(y: frame.minY)
                            .allowsHitTesting(false)
                    }
                    target(index: index, showsMarker: marker == index)
                        .frame(width: gutterWidth, height: frame.height)
                        .clipped()
                        .offset(y: frame.minY)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(name: viewport)
        .clipped()
        .popover(
            isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } }),
            attachmentAnchor: .rect(.rect(popoverAnchor)),
            arrowEdge: .leading
        ) {
            if let selection {
                DiffFeedbackEditor(selection: selection, feedback: feedback) {
                    self.selection = nil
                    queued = true
                }
            }
        }
        .overlay(alignment: .bottom) {
            if queued {
                Label("Feedback queued", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding()
                    .allowsHitTesting(false)
                    .task {
                        try? await Task.sleep(for: .seconds(2))
                        queued = false
                    }
            }
        }
        .onChange(of: lines) {
            hovered = nil
            selection = nil
        }
    }

    private var popoverAnchor: CGRect {
        guard let selection, let frame = frames[selection.range.lowerBound] else { return .zero }
        return CGRect(x: 0, y: max(frame.minY, 0), width: DiffMetrics.feedbackWidth, height: DiffMetrics.rowMinHeight)
    }

    private func target(index: Int, showsMarker: Bool) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                if showsMarker || (lines[index].oldLineNumber == nil && lines[index].newLineNumber == nil) {
                    let diameter = min(17, DiffMetrics.rowMinHeight - 1)
                    Image(systemName: "at")
                        .font(.system(size: diameter * 0.65, weight: .bold))
                        .foregroundStyle(showsMarker ? ClaudeTheme.codeBackground : ClaudeTheme.textTertiary)
                        .frame(width: diameter, height: diameter)
                        .background(showsMarker ? ClaudeTheme.accent : .clear, in: Circle())
                        .frame(width: DiffMetrics.feedbackWidth, height: DiffMetrics.rowMinHeight)
                        .allowsHitTesting(false)
                }
            }
            .onHover { inside in
                if inside { hovered = index } else if hovered == index { hovered = nil }
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(viewport))
                    .updating($drag) { value, state, _ in
                        state = selection(from: index, to: value.location.y)
                    }
                    .onEnded { value in
                        selection = selection(from: index, to: value.location.y)
                    }
            )
            .help("Click to add feedback or drag across line numbers to select a range")
            .accessibilityElement()
            .accessibilityLabel("Add feedback on \(DiffFeedbackSelection(lines: lines, anchor: index, end: index)?.location ?? "")")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                selection = DiffFeedbackSelection(lines: lines, anchor: index, end: index)
            }
    }

    private func selection(from start: Int, to y: CGFloat) -> DiffFeedbackSelection? {
        // A lazy stack also lays out rows outside the viewport. Only the visible
        // frames are supplied here so dragging past an edge stops at that edge.
        let end = frames.first { $0.value.minY <= y && y < $0.value.maxY }?.key
            ?? (y < 0 ? frames.keys.min() : frames.keys.max())
        return DiffFeedbackSelection(lines: lines, anchor: start, end: end ?? start)
    }
}

private struct DiffFeedbackEditor: View {
    let selection: DiffFeedbackSelection
    let feedback: DiffView.Feedback
    let didQueue: () -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var comment = ""
    @State private var queueUnavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Add to discussion", text: $comment, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(3...8)
                .focused($focused)
            HStack(spacing: 8) {
                Text(selection.location)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.cancelAction)
                Button("Queue feedback", systemImage: "checkmark", action: queue)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Queue feedback (⌘Return)")
            }
        }
        .padding(14)
        .frame(width: 330)
        .onAppear { focused = true }
        .alert("Couldn’t queue feedback", isPresented: $queueUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Reopen the diff in its original conversation to add feedback.")
        }
    }

    private func queue() {
        guard let message = selection.message(filePath: feedback.filePath, feedback: comment) else { return }
        guard feedback.onQueue(message) else {
            queueUnavailable = true
            return
        }
        didQueue()
    }
}
