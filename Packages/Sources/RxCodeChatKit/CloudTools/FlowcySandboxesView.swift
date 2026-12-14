import RxCodeCore
import SwiftUI

public struct FlowcySandboxesView: View {
    private let api: CloudAgentClient
    private let tap: () -> Void
    private let outcome: (Bool) -> Void
    @State private var filter = SandboxFilter.all
    @State private var sessions: [SandboxSession] = []
    @State private var summary: SandboxPage.Summary?
    @State private var cursor: String?
    @State private var requestID = UUID()
    @State private var detailID: String?
    @State private var loading = true
    @State private var paging = false
    @State private var error: String?

    public init(api: CloudAgentClient, tap: @escaping () -> Void = {}, outcome: @escaping (Bool) -> Void = { _ in }) {
        self.api = api
        self.tap = tap
        self.outcome = outcome
    }

    public var body: some View {
        #if os(macOS)
        if let detailID {
            VStack(spacing: 0) {
                HStack {
                    Button {
                        self.detailID = nil
                    } label: {
                        Label("Back to Sandboxes", systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
                Divider()
                detail(detailID)
            }
        } else {
            listing
        }
        #else
        listing.navigationDestination(item: $detailID) { id in detail(id) }
        #endif
    }

    private func detail(_ id: String) -> some View {
        FlowcySandboxDetailView(id: id, api: api, tap: tap, outcome: outcome) {
            await load(reset: true)
        }
        .id(id)
    }

    private var listing: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            sessionList
                .overlay {
                    if sessions.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                    }
                }
        }
        .background(ClaudeTheme.background)
        .navigationTitle("Sandboxes")
        .task(id: filter) {
            if sessions.isEmpty { await load(reset: true) }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let summary {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("\(summary.active) active", systemImage: "bolt.circle")
                            .font(.headline)
                        if let enabled = summary.scaleToZeroEnabled {
                            Text(enabled ? "Scale to zero enabled" : "Scale to zero disabled")
                                .font(.subheadline)
                                .foregroundStyle(ClaudeTheme.textSecondary)
                        }
                    }
                    if let provider = summary.activeProvider {
                        sandboxBadge(sandboxProvider(provider), color: ClaudeTheme.textSecondary)
                    }
                }
                Spacer()
                Button {
                    tap()
                    Task { await load(reset: true) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .help("Refresh Sandboxes")
                .disabled(loading)
            }

            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(SandboxFilter.allCases, id: \.self) { option in
                        Button {
                            guard option != filter else { return }
                            tap()
                            requestID = UUID()
                            loading = true
                            sessions = []
                            cursor = nil
                            error = nil
                            filter = option
                        } label: {
                            Text(option.rawValue.capitalized)
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(filter == option ? Color.accentColor.opacity(0.16) :
                                            Color.secondary.opacity(0.08), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(option == filter ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding()
    }

    private var sessionList: some View {
        List {
            ForEach(sessions) { session in
                Button {
                    tap()
                    detailID = session.id
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "shippingbox").foregroundStyle(ClaudeTheme.textSecondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(sandboxTitle(session)).font(.headline).lineLimit(1)
                            Text([session.agentName, sandboxProvider(session.provider), sandboxDate(session.createdAt)]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(ClaudeTheme.textSecondary)
                        }
                        Spacer()
                        sandboxBadge(sandboxLabel(session.status), color: sandboxStatusColor(session.status))
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if let error, !sessions.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if cursor != nil {
                Button(paging ? "Loading…" : "Load More") {
                    tap()
                    Task { await load(reset: false) }
                }
                .disabled(loading || paging)
            }
        }
        .listStyle(.plain)
        .scrollBounceBehavior(.always)
        .refreshable {
            tap()
            await load(reset: true)
        }
    }

    @ViewBuilder private var emptyState: some View {
        if loading {
            ProgressView("Loading Sandboxes…")
        } else if let error {
            ContentUnavailableView("Could Not Load Sandboxes", systemImage: "exclamationmark.triangle", description: Text(error))
        } else {
            ContentUnavailableView("No Sandboxes", systemImage: "shippingbox",
                                   description: Text("Sessions matching this filter will appear here."))
        }
    }

    private func load(reset: Bool) async {
        let id = UUID()
        let selection = filter
        let next = reset ? nil : cursor
        if reset {
            loading = true
            paging = false
        } else {
            guard next != nil, !loading, !paging else { return }
            paging = true
        }
        requestID = id
        error = nil
        defer {
            if requestID == id { loading = false; paging = false }
        }
        do {
            let page = try await api.sandboxes(filter: selection, cursor: next)
            guard !Task.isCancelled, requestID == id else { return }
            if reset { sessions = [] }
            var known = Set(sessions.map(\.id))
            sessions += page.items.filter { known.insert($0.id).inserted }
            cursor = page.pagination.hasMore && page.pagination.nextCursor != next ? page.pagination.nextCursor : nil
            summary = page.summary
        } catch {
            guard !Task.isCancelled, requestID == id else { return }
            self.error = error.localizedDescription
        }
    }
}

func sandboxProvider(_ value: String) -> String {
    switch value {
    case "opensandbox": "OpenSandbox"
    case "vercel": "Vercel"
    default: sandboxLabel(value)
    }
}

func sandboxLabel(_ value: String) -> String {
    value.replacingOccurrences(of: "_", with: " ").capitalized
}

func sandboxTitle(_ session: SandboxSession) -> String {
    if let title = session.title, !title.isEmpty { return title }
    return sandboxLabel(session.source)
}

func sandboxDate(_ value: String) -> String {
    let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value)
    let parsed = date ?? (try? Date.ISO8601FormatStyle().parse(value))
    return parsed?.formatted(date: .abbreviated, time: .shortened) ?? value
}

func sandboxStatusColor(_ status: String) -> Color {
    switch status {
    case "starting", "running": .blue
    case "succeeded": .green
    case "failed", "timed_out": .red
    case "terminated": .orange
    default: .secondary
    }
}

func sandboxBadge(_ title: String, color: Color) -> some View {
    Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
}
