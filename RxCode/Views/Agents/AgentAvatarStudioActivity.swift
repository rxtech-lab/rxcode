import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Tracks one local build from the first drawing to the finished model.
struct AvatarBuildTracker: View {
    let session: PetLookCreationSession
    @State private var showingLog = false

    private var activity: AvatarBuildActivity { session.activity }

    var body: some View {
        if activity.steps.isEmpty && session.messages.isEmpty {
            ContentUnavailableView("No Activity Yet", systemImage: "list.bullet.clipboard",
                                   description: Text("Preview a front view to follow each step here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !activity.steps.isEmpty {
                        summary
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(activity.steps) { step in
                                AvatarBuildStepRow(step: step, activity: activity, isLast: step.id == activity.steps.last?.id)
                            }
                        }
                    }
                    if !session.messages.isEmpty {
                        Button("Agent Log…", systemImage: "text.alignleft") { showingLog = true }
                            .accessibilityIdentifier("avatar-agent-log")
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .sheet(isPresented: $showingLog) { AvatarAgentLog(session: session) }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(headline).font(.headline)
                Spacer()
                Text("\(activity.completed) of \(activity.steps.count)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            ProgressView(value: Double(activity.completed), total: Double(activity.steps.count))
                .accessibilityLabel("Build progress")
        }
    }

    private var headline: String {
        switch activity.current?.state {
        case nil: "Ready to use"
        case .running: activity.current?.kind.title ?? ""
        case .waiting: "Waiting for your approval"
        case .failed: "Needs attention"
        case .stopped: "Stopped"
        case .pending, .done: "Up next"
        }
    }
}

private struct AvatarBuildStepRow: View {
    let step: AvatarBuildActivity.Step
    let activity: AvatarBuildActivity
    let isLast: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 4) {
                icon.frame(width: 20, height: 20)
                if !isLast {
                    Rectangle().fill(step.state == .done ? AnyShapeStyle(.green.opacity(0.5)) : AnyShapeStyle(.separator))
                        .frame(width: 2).frame(maxHeight: .infinity)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(step.kind.title)
                        .fontWeight(step.state == .running || step.state == .waiting ? .semibold : .regular)
                        .foregroundStyle(step.state == .pending ? .secondary : .primary)
                    Spacer(minLength: 8)
                    elapsed.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                detail
            }
            .padding(.bottom, isLast ? 0 : 18)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityValue(stateLabel)
    }

    @ViewBuilder private var icon: some View {
        switch step.state {
        case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: ProgressView().controlSize(.small)
        case .waiting: Image(systemName: "hand.raised.circle.fill").foregroundStyle(.tint)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .stopped: Image(systemName: "stop.circle.fill").foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        }
    }

    @ViewBuilder private var elapsed: some View {
        if step.state == .running, let started = step.started {
            TimelineView(.periodic(from: started, by: 1)) { context in
                Text(Self.format(.seconds(max(0, context.date.timeIntervalSince(started)))))
            }
        } else if let duration = step.duration {
            Text(Self.format(duration))
        }
    }

    @ViewBuilder private var detail: some View {
        if case .failed(let message) = step.state {
            Text(StudioErrorRow.friendly(message)).font(.callout).foregroundStyle(.red).textSelection(.enabled)
        } else if step.state == .waiting {
            Text("Check the portrait, then approve it or edit the design.").font(.callout).foregroundStyle(.secondary)
        }
        if step.kind == .layers, step.state != .pending, step.state != .done {
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 8) {
                ForEach(Live2DAvatar.layers, id: \.self) { layer in
                    let active = activity.activeLayers.contains(layer)
                    let saved = activity.savedLayers.contains(layer)
                    Label {
                        Text(Live2DAvatar.title(layer)).lineLimit(1)
                    } icon: {
                        Image(systemName: active ? "paintbrush.fill" : saved ? "checkmark" : "circle.dotted")
                            .foregroundStyle(active ? AnyShapeStyle(.tint) : saved ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
                            .frame(width: 14)
                    }
                    .font(.callout.weight(active ? .semibold : .regular))
                    .foregroundStyle(active || saved ? .primary : .secondary)
                    .accessibilityValue(active ? "Drawing" : saved ? "Saved" : "Not started")
                }
            }
            .padding(.top, 2)
        }
    }

    private var stateLabel: String {
        switch step.state {
        case .pending: "Not started"
        case .running: "In progress"
        case .waiting: "Waiting for you"
        case .done: "Done"
        case .stopped: "Stopped"
        case .failed: "Failed"
        }
    }

    private static func format(_ duration: Duration) -> String {
        duration.formatted(.time(pattern: .minuteSecond))
    }
}

/// The designer's own words and tool calls, for troubleshooting.
struct AvatarAgentLog: View {
    let session: PetLookCreationSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                ForEach(session.messages) { message in
                    let text = Self.readable(message.content)
                    if !text.isEmpty || !message.toolCalls.isEmpty {
                        Section(message.role == .user ? "You" : "Agent") {
                            if !text.isEmpty {
                                MarkdownContentView(text: text, showsTrailingCursor: message.isStreaming, style: .rxCodeCompact)
                            }
                            ForEach(message.toolCalls) { tool in
                                Label {
                                    Text(ToolActionName.systemLabel(for: tool.name) ?? ToolActionName.fallbackLabel(for: tool.name))
                                } icon: {
                                    if tool.isError { Image(systemName: "xmark.circle.fill").foregroundStyle(.red) }
                                    else if tool.result != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                                    else { Image(systemName: "clock").foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Agent Log")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .frame(minWidth: 520, idealWidth: 580, minHeight: 480, idealHeight: 600, maxHeight: .infinity)
    }

    /// The agent ends with a machine-readable file path that only the app needs.
    static func readable(_ text: String) -> String {
        guard PetLookCreationSession.packPath(from: text) != nil,
              let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return text }
        return (text[..<start] + text[text.index(after: end)...])
            .replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
