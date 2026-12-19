import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension AppState {
    // MARK: - Stream Inactivity Watchdog

    /// Wall-clock seconds of stream silence after which the watchdog decides
    /// the agent is wedged and force-cleans the session. Sized to cover long
    /// legitimate gaps — model thinking, a slow `Bash` tool, an LLM-side
    /// rate-limit retry — without being so generous that a truly stuck thread
    /// stays stuck for the rest of the user's session.
    static let streamInactivityTimeout: TimeInterval = 600

    /// How often the watchdog wakes up to recompute the gap. Short enough that
    /// the unstick fires within a few seconds of the threshold without burning
    /// CPU when the stream is healthy.
    static let streamInactivityPollInterval: UInt64 = 15 * 1_000_000_000

    /// Seconds a Claude Code turn may wait for its `result` after the reply
    /// has ended with no tool call left to run. The CLI normally sends it as
    /// soon as its Stop hooks finish; some runs hang there instead and keep
    /// the thread streaming until the inactivity timeout. The reply is already
    /// in the transcript by then, so stopping the CLI loses nothing.
    static let stalledReplyTimeout: TimeInterval = 120

    /// Spawn a background poller that unblocks the session when the agent goes
    /// silent without finishing. Without this, a dead/wedged CLI would leave
    /// `isStreaming`/`activeStreamId` set forever — every subsequent send into
    /// the same thread would no-op silently, which is why users had to start a
    /// brand new thread to "fix" a stuck one.
    ///
    /// Self-cancels when the session is no longer streaming, when ownership
    /// has moved to another stream, or when no events have been recorded yet.
    /// Otherwise on threshold-cross it cancels the backend (so the CLI process
    /// gets SIGINT/SIGKILL), cancels the stream task (so `processStream`'s
    /// `for await` unblocks), force-finalizes session state, and surfaces an
    /// error bubble in the foreground window if the user is looking at it.
    @MainActor
    func startStreamWatchdog(
        streamId: UUID,
        sessionKey initialKey: String,
        agentProvider: AgentProvider,
        projectID: UUID,
        in window: WindowState
    ) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.streamInactivityPollInterval)
                guard !Task.isCancelled else { return }
                guard let self else { return }

                // Resolve the live session key — the CLI may have rotated
                // session_id mid-stream (compact_boundary, pending → real
                // promotion), so the key the watchdog was spawned with may
                // have been renamed under it.
                let currentKey = self.resolveCurrentSessionId(initialKey)
                let state = self.stateForSession(currentKey)

                guard state.isStreaming, state.activeStreamId == streamId else { return }

                if Self.isStalledAfterReply(state, provider: agentProvider, now: Date()) {
                    let wait = Int(Date().timeIntervalSince(state.replyEndedAt ?? Date()))
                    self.logger.error("[Stream:Watchdog] reply ended \(wait)s ago with no result on session=\(currentKey, privacy: .public) stream=\(streamId) — stopping the CLI to complete the turn")
                    self.sessionStates[currentKey]?.stalledReplyStreamId = streamId
                    // The stop makes the backend report a failure, which the
                    // stream loop turns into a normal completion. The
                    // inactivity check below still covers a stop that hangs.
                    await self.backend(for: agentProvider, streamID: streamId)
                        .cancel(streamId: self.backendStreamID(streamId))
                    continue
                }

                // A live "backend agent" background task can legitimately run
                // silent for far longer than the inactivity timeout while the
                // turn waits to run its autonomous follow-up. Don't force-clean
                // (which would SIGKILL the CLI and the task) while one is pending.
                guard state.liveBackgroundTaskIds.isEmpty else { continue }

                guard let last = state.lastStreamEventDate else { continue }

                let gap = Date().timeIntervalSince(last)
                guard gap >= Self.streamInactivityTimeout else { continue }

                self.logger.error("[Stream:Watchdog] no events for \(Int(gap))s on session=\(currentKey, privacy: .public) stream=\(streamId) — force-cleaning")

                let turnBackend = self.backend(for: agentProvider, streamID: streamId)
                let attemptID = self.backendStreamID(streamId)
                self.sessionStates[currentKey]?.streamTask?.cancel()
                let message = "Agent stopped responding after \(Int(gap))s of silence."
                await self.interruptStream(sessionID: currentKey, streamID: streamId, projectID: projectID, message: message)
                await turnBackend.cancel(streamId: attemptID)
                if window.currentSessionId == currentKey {
                    window.errorMessage = message
                    window.showError = true
                }
                return
            }
        }
    }

    /// Whether a Claude Code turn's reply ended long enough ago that its
    /// missing `result` means the CLI is stuck, not still working.
    ///
    /// Claude Code only: its CLI sends `result` right after the reply. Other
    /// providers can end a message and keep working without a visible event.
    static func isStalledAfterReply(
        _ state: SessionStreamState, provider: AgentProvider, now: Date
    ) -> Bool {
        guard provider == .claudeCode, state.stalledReplyStreamId == nil,
              let ended = state.replyEndedAt,
              state.liveBackgroundTaskIds.isEmpty, state.pendingSteers.isEmpty,
              !state.hasUnfinishedToolCall else { return false }
        return now.timeIntervalSince(ended) >= stalledReplyTimeout
    }

    /// Events that leave a finished reply finished: the usage-only message
    /// boundary and rate-limit notices. Anything else means the agent is
    /// still producing output.
    static func keepsReplyEnded(_ event: StreamEvent) -> Bool {
        switch event {
        case .assistant(let message): message.content.isEmpty
        case .rateLimitEvent: true
        default: false
        }
    }
}

extension SessionStreamState {
    /// Whether a tool call in the current turn is still waiting for its result.
    /// Calls whose result arrived but has not been flushed yet count as done.
    var hasUnfinishedToolCall: Bool {
        let delivered = Set(pendingToolResults.map(\.toolUseId))
        let turnStart = messages.lastIndex { $0.role == .user }.map { $0 + 1 } ?? 0
        return messages[turnStart...].contains { message in
            message.role == .assistant && message.toolCalls.contains {
                $0.result == nil && !$0.isKeepAlways && !delivered.contains($0.id)
            }
        }
    }
}
