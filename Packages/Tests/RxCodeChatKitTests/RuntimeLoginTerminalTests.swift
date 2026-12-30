import Foundation
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor @Test func runtimeTerminalOutput() {
    var output = LoginTerminalOutput()
    var prompt = RuntimeLoginPrompt()
    prompt.output = "Search: \u{1b}["
    #expect(output.update(prompt).elementsEqual(prompt.output.utf8))
    #expect(output.update(prompt).isEmpty)
    prompt.output += "2K"
    #expect(output.update(prompt).elementsEqual("2K".utf8))

    prompt.outputByteCount = prompt.output.utf8.count + 3
    prompt.output = "2K字"
    #expect(output.update(prompt).elementsEqual("字".utf8))
    prompt.outputByteCount! += 100
    prompt.output = "new screen"
    #expect(output.update(prompt).elementsEqual("\u{1b}cnew screen".utf8))
}

#if os(macOS)
import AppKit
import SwiftTerm
import SwiftUI

@MainActor @Test func runtimeSignInTerminalKeyboard() async throws {
    _ = NSApplication.shared
    let machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "Build Server")
    let client = RuntimeClient(id: .opencode, name: "OpenCode (ACP)", version: nil, path: "opencode")
    var received = Data()
    var size: RuntimeTerminalSize?
    let view = RuntimeSignIn(machine: machine, client: client) { operation, _ in
        if case .input(_, let data) = operation {
            try await Task.sleep(for: .milliseconds(50))
            #expect(data.count <= 4096)
            received.append(data)
        }
        if case .poll(_, let dimensions) = operation { size = dimensions }
        var prompt = RuntimeLoginPrompt()
        prompt.interactive = true
        prompt.output = "● OpenCode\r\n○ OpenAI"
        if !received.isEmpty { prompt.output += "\u{1b}[1;1H○\u{1b}[2;1H●" }
        return prompt
    }
    let host = NSHostingView(rootView: view.background(.background))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                          styleMask: .titled, backing: .buffered, defer: false)
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    for _ in 0..<100 where size == nil {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect((size?.columns ?? 0) > 50)
    let terminal = try #require(window.firstResponder as? TerminalView)

    func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        window.sendEvent(event)
    }
    try key(125, "\u{f701}", [.numericPad, .function])
    try key(126, "\u{f700}", [.numericPad, .function])
    try key(0, "a")
    try key(49, " ")
    try key(51, "\u{7f}")
    try key(53, "\u{1b}")
    try key(36, "\r")
    let expected = Data("\u{1b}[B\u{1b}[Aa \u{7f}\u{1b}\r".utf8)
    for _ in 0..<100 where received.count < expected.count {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(Array(received) == Array(expected))
    #expect(window.firstResponder === terminal)
    // The terminal applies the provider redraw on the next main queue turn.
    for _ in 0..<100 {
        terminal.selectAll(nil)
        if terminal.getSelection()?.contains("● OpenAI") == true { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(terminal.getSelection()?.contains("● OpenAI") == true)
    let paste = String(repeating: "字", count: 1800)
    terminal.insertText(paste, replacementRange: NSRange(location: NSNotFound, length: 0))
    let combined = expected + Data(paste.utf8)
    for _ in 0..<100 where received.count < combined.count {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(received == combined)
}
#endif
