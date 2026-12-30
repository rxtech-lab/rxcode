import Foundation
import RuntimeProtocol

/// Admission and replay rules shared by the headless host and observing clients.
public enum ConversationState {
    public static func validate(_ submission: RuntimeSubmission, after latest: RuntimeRun) throws {
        let retry = submission.conversationID == latest.conversationID
            && latest.canRetryPersonalLaunch(model: submission.model)
        guard !latest.phase.active, latest.id == submission.parent,
              submission.conversationID == nil || submission.conversationID == latest.conversationID,
              submission.switchesAgentClient(after: latest)
                || (submission.canFollow(latest.submission) && (latest.session != nil || latest.isVoiceCall || retry)) else {
            throw RuntimeFailure("This conversation changed. Refresh before sending again.")
        }
    }

    /// A page may repeat the last turn with only subsequent events. Preserve the
    /// prefix and accept phase and approval changes even when no text arrived.
    public static func append(_ page: [RuntimeRun], to timeline: inout [RuntimeRun]) throws {
        for var turn in page {
            if let last = timeline.last {
                if turn.id == last.id {
                    guard last.submission == turn.submission else { throw RuntimeFailure("Invalid run identity") }
                    let seen = last.events.last?.id ?? 0
                    turn.events = last.events + turn.events.filter { $0.id > seen }
                    timeline.removeLast()
                } else {
                    guard turn.follows(last) else { throw RuntimeFailure("Unexpected conversation change") }
                }
            }
            timeline.append(turn)
        }
    }
}
