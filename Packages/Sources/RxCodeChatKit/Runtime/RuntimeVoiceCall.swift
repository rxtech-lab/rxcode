import AVFoundation
import RuntimeProtocol
import RxMobileVoice
import RxMobileVoiceUI
import SwiftUI

/// Only text travels to Linux. The existing chat owns polling and approvals.
struct RuntimeVoiceCall: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @AppStorage(VoiceLocale.storageKey) private var locale = Locale.current.identifier
    let machine: ExecutionMachine
    let agent: RuntimeAgent
    let workspace: RuntimeWorkspace?
    @Binding var timeline: [RuntimeRun]
    #if os(iOS)
    @State var speech = ComposerSpeechRecognizer(audioSession: MobileAudioSession.shared)
    #else
    @State var speech = ComposerSpeechRecognizer()
    #endif
    var submit: (RuntimeSubmission, ExecutionMachine) async throws -> RuntimeRun = { message, machine in
        let response = try await RuntimeDirectory.shared.request(.submit(message), on: machine)
        guard let run = response.runs?.first else { throw RuntimeFailure("Missing acknowledgement") }
        return run
    }
    @State private var speaking = false
    @State private var speaker = AVSpeechSynthesizer()
    @State private var muted = false
    @State private var phase: LocalizedStringKey = "Connecting…"
    @State private var caption = ""
    @State private var failure: String?
    @State private var ended = false
    @State private var playback = UUID()

    var body: some View {
        screen
            .task { await converse() }
            .sensoryFeedback(.selection, trigger: muted)
            .onChange(of: scene) { if scene == .background { end() } }
            .onDisappear { stopAudio() }
    }

    private func toggleMute() {
        muted.toggle()
        if muted { speech.cancel() }
    }

    #if os(iOS)
    /// Matches the shared call screen, which needs a live audio connection.
    private var screen: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                RuntimeAvatar(agent: agent, machine: machine, size: 104)
                    .clipShape(.circle)
                    .accessibilityHidden(true)
                    .padding(.bottom, 8)
                Text(agent.name)
                    .font(.largeTitle).multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.6)
                    .accessibilityIdentifier("mobile-voice-call-target")
                Text(phase).font(.title3).foregroundStyle(.white.opacity(0.7))
                    .accessibilityIdentifier("mobile-voice-call-status")
            }
            .padding(.top, 76)
            ScrollView {
                if let failure { Text(failure).foregroundStyle(.orange).multilineTextAlignment(.center) }
                else { MarkdownContentView(text: speech.isBusy ? speech.transcript : caption) }
            }
            .defaultScrollAnchor(.center, for: .alignment)
            .padding(.vertical, 24)
            HStack(spacing: 40) {
                control("Mute", symbol: muted ? "mic.slash.fill" : "mic.slash", isOn: muted, action: toggleMute)
                    .disabled(failure != nil).opacity(failure == nil ? 1 : 0.45)
                    .accessibilityLabel(muted ? Text("Unmute") : Text("Mute"))
                    .accessibilityIdentifier("mobile-call-mute")
                control("Skip Reply", symbol: "forward.end.fill", isOn: false) { speaker.stopSpeaking(at: .immediate) }
                    .disabled(!speaking).opacity(speaking ? 1 : 0.45)
            }
            Button(action: end) {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .frame(width: 76, height: 76)
                    .background(.red, in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("End Call")
            .accessibilityIdentifier("mobile-call-hang-up")
            .padding(.top, 36)
            Text("Update the runtime and install Codex on it to talk with live audio.")
                .font(.caption).foregroundStyle(.white.opacity(0.6)).multilineTextAlignment(.center)
                .padding(.vertical, 16)
        }
        .padding(.horizontal, 24)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(colors: [Color(white: 0.22), Color(white: 0.06)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
    }

    private func control(_ title: LocalizedStringKey, symbol: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(isOn ? .black : .white)
                    .frame(width: 68, height: 68)
                    .background(isOn ? .white : .white.opacity(0.18), in: .circle)
                Text(title).font(.caption).foregroundStyle(.white.opacity(0.85))
            }
        }
        .buttonStyle(.plain)
    }
    #else
    private var screen: some View {
        VStack(spacing: 16) {
            Label(machine.name, systemImage: "server.rack").foregroundStyle(.secondary)
            Spacer()
            RuntimeAvatar(agent: agent, machine: machine, size: 96)
            Text(agent.name).font(.largeTitle.bold())
            Text(phase).font(.headline).foregroundStyle(.secondary)
            ScrollView {
                if let failure { Text(failure).foregroundStyle(.orange) }
                else { MarkdownContentView(text: speech.isBusy ? speech.transcript : caption) }
            }.frame(maxHeight: 170)
            Spacer()
            HStack(spacing: 32) {
                Button(muted ? "Unmute" : "Mute", systemImage: muted ? "mic.slash.fill" : "mic.fill", action: toggleMute)
                    .disabled(failure != nil)
                Button("End Call", systemImage: "phone.down.fill", role: .destructive) { end() }
                    .buttonStyle(.glassProminent).tint(.red)
                Button("Skip Reply", systemImage: "forward.end.fill") {
                    speaker.stopSpeaking(at: .immediate)
                }.disabled(!speaking)
            }
            .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.extraLarge)
            Text("Speech is transcribed on this device and sent to the chat after a pause.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .runtimeSize()
    }
    #endif

    private func end() {
        stopAudio()
        dismiss()
    }

    private func stopAudio() {
        ended = true
        speech.cancel()
        speaker.stopSpeaking(at: .immediate)
        #if os(iOS)
        MobileAudioSession.shared.release(playback)
        #endif
    }

    private func listen() async throws -> String {
        phase = "Listening…"
        speech.resetHistory()
        speech.transcript = ""
        await speech.start(localeIdentifier: locale)
        var last = ""
        var changed = Date.now
        while speech.isBusy && !muted && !ended {
            try await Task.sleep(for: .milliseconds(150))
            if last != speech.transcript {
                last = speech.transcript
                changed = .now
            } else if !last.isEmpty && Date.now.timeIntervalSince(changed) > 1.6 {
                speech.finish()
            }
        }
        if let message = speech.errorMessage { throw RuntimeFailure(message) }
        return muted || ended ? "" : speech.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func converse() async {
        ComposerVoiceSession.interruptForCall()
        do {
            while !ended && !Task.isCancelled {
                if muted {
                    phase = "Muted"
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                let prompt = try await listen()
                try Task.checkCancellation()
                guard !prompt.isEmpty, !ended else { continue }
                caption = prompt
                phase = "Waiting for a reply…"
                let last = timeline.last
                let submission = RuntimeSubmission(workspace: workspace?.id, agent: agent.id,
                    parent: last?.session == nil && last?.isVoiceCall != true ? nil : last?.id, provider: agent.provider,
                    model: agent.model, prompt: prompt, taskID: last?.submission.taskID,
                    conversationID: last?.conversationID, permissionMode: last?.submission.permissionMode)
                let run = try await submit(submission, machine)
                timeline.append(run)
                while timeline.last?.phase.active == true && !ended {
                    if timeline.last?.pending != nil { end(); return }
                    try await Task.sleep(for: .milliseconds(250))
                }
                try Task.checkCancellation()
                guard !ended, let result = timeline.last else { return }
                guard result.phase == .completed else {
                    throw RuntimeFailure(result.failure ?? "The agent stopped. Check the conversation.")
                }
                caption = result.events.filter { $0.kind == .text }.map(\.text).joined()
                if !caption.isEmpty {
                    phase = "Speaking…"
                    #if os(iOS)
                    try await MobileAudioSession.shared.activate(for: playback, category: .playback,
                        mode: .spokenAudio, options: []).value
                    #endif
                    guard !ended && !Task.isCancelled else { return }
                    let text = (try? AttributedString(markdown: caption)).map { String($0.characters) } ?? caption
                    let utterance = AVSpeechUtterance(string: text)
                    utterance.voice = AVSpeechSynthesisVoice(language: VoiceLocale.normalized(locale))
                    speaking = true
                    speaker.speak(utterance)
                    repeat { try await Task.sleep(for: .milliseconds(200)) } while speaker.isSpeaking && !ended
                    speaking = false
                    #if os(iOS)
                    MobileAudioSession.shared.release(playback)
                    #endif
                }
            }
        } catch {
            stopAudio()
            phase = "Call ended"
            failure = error.localizedDescription
        }
    }
}
