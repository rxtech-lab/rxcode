import Foundation
import RuntimeProtocol
import RxCodeRuntimeCore
import Testing

@Test func toolInputsAndFailuresPreserveIdentity() throws {
    var tools = ToolEvents()
    let started = tools.start(id: "tool", name: "Bash")
    let start = try #require(started)
    #expect(start.failed == nil)
    let json = #"{"command":"check"}"#
    let input = try #require(tools.input(id: "tool", json: Data(json.utf8)))
    #expect(tools.start(id: "other", name: "Read")?.name == "Read")
    let completed = tools.result(id: "tool", output: "failed", failed: true)
    let outcome = try #require(completed)
    #expect(input.id == outcome.id && input.name == outcome.name)
    #expect(input.failed == nil && input.inputJSON == json)
    #expect(outcome.output == "failed" && outcome.failed == true)
    #expect(tools.result(id: "tool", output: "duplicate", failed: false) == nil)
    #expect(tools.start(id: String(repeating: "a", count: 513), name: "Read") == nil)
    #expect(tools.input(id: "other", json: Data(count: 32_001)) == nil)
    let large = String(repeating: "x", count: 32_001)
    #expect(tools.result(id: "other", output: large, failed: false)?.output?.count == 32_000)
    let legacy = try JSONDecoder().decode(RuntimeRun.Event.self, from: Data(#"{"id":1,"kind":"tool","text":"Bash"}"#.utf8))
    #expect(legacy.tool == nil)
}
