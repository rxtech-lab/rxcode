import RxCodeChatKit
import SwiftUI

/// The main chat layout, with room for an extra banner specific to its window.
struct ThreadChatView<Banner: View>: View {
    var serverAddress: String?
    @ViewBuilder var banner: () -> Banner

    var body: some View {
        ChatView(leadingInputAccessory: {
            ChatModelControls()
        }, inputAccessory: {
            EmptyView()
        }, bottomAccessory: {
            PromptSuggestionStrip()
        }, aboveInputAccessory: {
            VStack(spacing: 8) {
                AgentConfirmationBanner()
                PermissionQueueBanner()
                ComputerUsePreviewBanner()
                ThreadComposerBanner()
                banner()
            }
        }, composerFooter: {
            ComposerContextFooter(serverAddress: serverAddress)
        }, statusAccessory: {
            ThreadUsageStatusAccessory()
        })
    }
}
