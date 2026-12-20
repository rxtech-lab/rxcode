import RxCodeChatKit
import SwiftUI

struct MobileStreamingIndicator: View {
    var isThinking: Bool = false

    var body: some View {
        StreamingIndicatorView(isThinking: isThinking)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
