import SwiftUI

/// Loads the next page while the end of a list is on screen.
struct PageLoadingFooter<Position: Equatable>: View {
    /// Changes whenever a page finishes, so a short page is followed by the next one.
    let position: Position
    var isLoading = false
    var hasFailed = false
    let load: () -> Void
    @State private var isVisible = false

    var body: some View {
        Group {
            if hasFailed {
                VStack(spacing: 8) {
                    Text("Couldn't load more.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Try Again") {
                        MobileHaptics.buttonTap()
                        load()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("page-loading-retry")
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .onAppear {
            isVisible = true
            loadIfNeeded()
        }
        .onDisappear { isVisible = false }
        .onChange(of: position) { loadIfNeeded() }
        .onChange(of: isLoading) { loadIfNeeded() }
    }

    private func loadIfNeeded() {
        guard isVisible, !isLoading, !hasFailed else { return }
        load()
    }
}
