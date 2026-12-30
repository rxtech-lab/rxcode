@testable import RxCodeChatKit
import SwiftUI
import XCTest

extension RuntimeVisualTests {
    func testAgentTerminals() async throws {
        try await capture("Terminal cards", view: AgentTerminalSample.cards())
        for (name, request) in [
            ("Terminal password", AgentTerminalSample.password), ("Terminal choice", AgentTerminalSample.choice),
            ("Terminal sign-in", AgentTerminalSample.signIn), ("Live terminal", AgentTerminalSample.takeover)
        ] {
            try await capture(name, delay: .milliseconds(1500), view: Color.clear.sheet(isPresented: .constant(true)) {
                AgentTerminalSample.sheet(request)
            })
        }
    }
}
