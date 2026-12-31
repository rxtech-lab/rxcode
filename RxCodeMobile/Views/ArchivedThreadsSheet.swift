import RxCodeCore
import RxCodeSync
import SwiftUI

/// A project's archived threads, read from the Mac one page at a time.
struct ArchivedThreadsSheet: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    let onOpen: (String) -> Void
    @State private var threads: [SessionSummary] = []
    @State private var cursor: ThreadPageCursor?
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            content
                .background(MobileCard.pageBackground)
                .navigationTitle("Archived Threads")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") {
                            MobileHaptics.buttonTap()
                            dismiss()
                        }
                    }
                }
        }
        .task { await loadMore() }
    }

    @ViewBuilder
    private var content: some View {
        if !threads.isEmpty {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(threads) { thread in
                        MobileThreadCard(session: thread, isSelected: false, onSelect: {
                            onOpen(thread.id)
                            dismiss()
                        })
                    }
                    if hasMore {
                        PageLoadingFooter(position: threads.count, isLoading: isLoading, hasFailed: errorMessage != nil) {
                            Task { await loadMore() }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .accessibilityIdentifier("archived-threads-list")
        } else if let errorMessage {
            ContentUnavailableView {
                Label("Couldn't Load Threads", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("Try Again") {
                    MobileHaptics.buttonTap()
                    Task { await loadMore() }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if hasMore {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("No Archived Threads", systemImage: "archivebox")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func loadMore() async {
        guard hasMore, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil
        do {
            let page = try await state.threadPage(ThreadPageRequest(
                projectId: projectID, archived: true, after: cursor, limit: ThreadPaging.pageSize
            ))
            // A thread archived while the sheet is open can shift the pages.
            let known = Set(threads.map(\.id))
            threads += page.sessions.filter { !known.contains($0.id) }
            cursor = page.cursor
            hasMore = page.remainingCount > 0
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
