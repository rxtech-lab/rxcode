import RxCodeCore
import SwiftUI

/// Resolve before confirmation so the text and destination cannot change under an open alert.
public struct JSONUIChatDelivery {
    public let destination: String
    public let send: @MainActor (UUID) async throws -> Void

    public init(_ destination: String, send: @escaping @MainActor (UUID) async throws -> Void) {
        self.destination = destination
        self.send = send
    }
}

public typealias JSONUIChatHost = @MainActor @Sendable (JSONUIChatMessage) throws -> JSONUIChatDelivery

public extension EnvironmentValues {
    @Entry var jsonUIChatHost: JSONUIChatHost? = nil
}

struct JSONUIChatButton: View {
    let label: String
    let message: JSONUIChatMessage
    let interaction: JSONUIInteraction
    let id: String
    @Environment(\.jsonUIChatHost) private var host
    @State private var delivery: JSONUIChatDelivery?

    var body: some View {
        Button {
            do {
                guard let host else { throw JSONUIChatError.unavailable }
                delivery = try host(message)
                interaction.feedback += 1
            } catch {
                interaction.notice = error.localizedDescription
            }
        } label: {
            Label(label, systemImage: "paperplane")
        }
        .buttonStyle(.bordered)
        .frame(minHeight: 44)
        .disabled(host == nil || interaction.usesInlineRoot || interaction.chatSending)
        .alert("Send message?", isPresented: Binding(
            get: { delivery != nil }, set: { if !$0 { delivery = nil } }
        ), presenting: delivery) { target in
            Button("Send") { interaction.sendChat(message, id: id, to: target) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text(verbatim: target.destination + "\n\n" + message.text)
        }
    }
}
