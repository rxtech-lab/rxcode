import AVFoundation
import RxCodeChatKit
import RxMobileVoice
import RxMobileVoiceUI
import SwiftUI

typealias MobileVoiceInputSession = ComposerVoiceSession
typealias MobileVoiceRecordingContent = VoiceRecordingContent
typealias MobileVoiceReviewContent = VoiceReviewContent
typealias MobileComposerButton = VoiceComposerButton

extension ComposerVoiceSession {
    convenience init() {
        self.init(
            speech: MobileSpeechRecognizer(audioSession: MobileAudioSession.shared),
            canRecord: { MobileCallCoordinator.shared.current == nil },
            buttonTap: MobileHaptics.buttonTap,
            didReview: MobileHaptics.connected
        )
    }
}

extension View {
    /// Language sheet, permission alerts, draft syncing and audio lifecycle for a voice composer.
    func mobileVoiceInput(session: MobileVoiceInputSession, text: Binding<String>) -> some View {
        mobileVoiceInput(
            session: session,
            text: text,
            onTap: MobileHaptics.buttonTap,
            onError: MobileHaptics.connectionError
        )
    }
}

struct MobileVoiceMicButton: View {
    @Binding var text: String
    var session: MobileVoiceInputSession

    var body: some View {
        RxMobileVoiceUI.MobileVoiceMicButton(
            text: $text,
            session: session,
            isDisabled: MobileCallCoordinator.shared.current != nil
        )
    }
}

struct MobileVoiceCancelButton: View {
    var action: () -> Void

    var body: some View {
        MobileComposerSideButton(title: "Discard Voice Message", systemImage: "xmark") {
            MobileHaptics.buttonTap()
            action()
        }
        .accessibilityIdentifier("voice-input-cancel")
    }
}

/// Plain task input with inline recording and transcript review.
struct MobileTaskVoiceField: View {
    @Binding var text: String
    let placeholder: String
    @State private var session = MobileVoiceInputSession()
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if session.isPresented {
                MobileComposerButton("Discard Recording", systemImage: "xmark") {
                    MobileHaptics.buttonTap()
                    text = session.discard()
                }
            }
            switch session.mode {
            case .idle:
                TextField(placeholder, text: $text, axis: .vertical)
                    .lineLimit(1...8)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .frame(maxWidth: .infinity, alignment: .leading)
                MobileVoiceMicButton(text: $text, session: session)
            case .recording:
                MobileVoiceRecordingContent(session: session)
            case .review:
                MobileVoiceReviewContent(session: session, canSend: true, onSend: {
                    text = session.draft
                    session.endReview()
                }, onEdit: {
                    text = session.draft
                    session.endReview()
                    isFocused = true
                }, sendTitle: "Use Text")
            }
        }
        .frame(minHeight: 44)
        .animation(.snappy, value: session.mode)
        .mobileVoiceInput(session: session, text: $text)
        .onChange(of: session.mode) { _, mode in
            if mode == .recording { isFocused = false }
        }
    }
}
