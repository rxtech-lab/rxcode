import SwiftUI

extension SessionsList {
    // MARK: - Loading Indicator

    var loadingIndicator: some View {
        HStack {
            Spacer()
            ProgressView()
                .padding(.vertical, 20)
            Spacer()
        }
    }

    // MARK: - Empty State

    var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.tertiary)

            Text("No Threads")
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)

            Text("Start a new conversation to get help with your project.")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Button {
                MobileHaptics.buttonTap()
                showingNewThread = true
            } label: {
                Label("New Thread", systemImage: "plus")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Search Modifier

struct SessionsListSearchModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var searchText: String
    @Binding var displayLimit: Int
    let pageSize: Int
    let state: MobileAppState

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(
                    text: $searchText,
                    placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Global search"
                )
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .onChange(of: searchText) { _, newValue in
                    // Restart paging so search results always begin at the top.
                    displayLimit = pageSize
                    state.updateSearchQuery(newValue)
                }
                .onDisappear {
                    state.updateSearchQuery("")
                }
        } else {
            content
        }
    }
}

struct ThreadSheets: ViewModifier {
    @EnvironmentObject private var state: MobileAppState
    let projectID: UUID
    @Binding var showingNewThread: Bool
    @Binding var showingTasks: Bool
    @State private var createdSessionID: String?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingNewThread, onDismiss: {
                guard let id = createdSessionID else { return }
                createdSessionID = nil
                let resolved = state.runtimeSession == nil ? state.resolveSessionID(id) : id
                state.pendingDeepLink = MobileDeepLink(sessionID: resolved, projectID: projectID)
            }) {
                NewThreadSheet(projectID: projectID) { newSessionID in
                    createdSessionID = newSessionID
                }
                .environmentObject(state)
                .mobileSheetPresentation()
            }
            .sheet(isPresented: $showingTasks) {
                NavigationStack {
                    MobileTaskBoardView(projectID: projectID) { sessionID in
                        state.pendingDeepLink = MobileDeepLink(sessionID: sessionID, projectID: projectID)
                    }
                    .environmentObject(state)
                }
                // This sheet closes with its own Done button, not the workspace's.
                .environment(\.closeRemoteWorkspace, nil)
                .mobileSheetPresentation([.large])
            }
    }
}
