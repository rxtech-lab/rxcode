import RuntimeProtocol
import RxCodeCore
import SwiftUI

/// A live call with an agent on a paired runtime. The host app owns the audio and
/// the call screen. The runtime only exchanges the connection details with Codex.
@MainActor
public struct RemoteAgentCall {
    public let contact: RemoteAgentContact
    let parent: RuntimeRun?
    let request: (RuntimeCommand) async throws -> RuntimeReply
    /// Shows the call's turn in the open conversation.
    let started: (RuntimeRun) -> Void

    public func start(_ id: UUID, sdp: String) async throws -> RuntimeCallState {
        let offer = RuntimeCallOffer(id: id, agent: contact.agent.id, parent: parent?.id,
                                     conversationID: parent?.conversationID, sdp: sdp)
        let reply = try await request(.call(.start(offer)))
        guard let call = reply.call, call.id == id, let run = reply.runs?.first else {
            throw RuntimeFailure(String(localized: "\(contact.machineName) did not accept the call.", bundle: .module))
        }
        started(run)
        return call
    }

    public func poll(_ id: UUID) async throws -> RuntimeCallState {
        guard let call = try await request(.call(.poll(id))).call else { throw URLError(.badServerResponse) }
        return call
    }

    public func end(_ id: UUID) async throws {
        _ = try await request(.call(.end(id)))
    }
}

extension RuntimeStatus {
    /// Codex speaks for every agent, whichever client answers its messages.
    var canCallAgents: Bool { allows(.voiceCalls) && installed.contains(.codex) }
}

extension EnvironmentValues {
    @Entry var remoteAgentCaller: (@MainActor (RemoteAgentCall) -> Void)?
}

extension View {
    /// Without a caller, or on a runtime that can't place calls, the chat falls back
    /// to transcribing speech on this device.
    public func remoteAgentCaller(_ dial: @escaping @MainActor (RemoteAgentCall) -> Void) -> some View {
        environment(\.remoteAgentCaller, dial)
    }

    /// The same presentation as a call to a Mac: full screen on iPhone.
    @ViewBuilder
    func runtimeCallPresentation<Call: View>(isPresented: Binding<Bool>, @ViewBuilder call: @escaping () -> Call) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            fullScreenCover(isPresented: isPresented, content: call)
        } else {
            sheet(isPresented: isPresented, content: call)
        }
        #else
        sheet(isPresented: isPresented, content: call)
        #endif
    }
}
