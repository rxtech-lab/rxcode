import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

@Test func legacyJournalUsesParentLinksAndPreservesIndependentTasks() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let workspace = UUID(), task = UUID(), macID = UUID()
    func legacy(_ parent: UUID? = nil, taskID: UUID? = nil) throws -> UUID {
        var run = RuntimeRun(submission: .init(workspace: workspace, parent: parent, provider: .codex,
                                               prompt: "Identical title", taskID: taskID))
        run.session = "shared"
        run.phase = .completed
        run.add(.text, "Hello")
        let bytes = try JSONEncoder().encode(run)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("conversationID"))
        try bytes.write(to: f.root.appendingPathComponent("tasks/\(run.id).json"))
        return run.id
    }
    var phone = [try legacy()]
    for _ in 1...60 { phone.append(try legacy(phone.last)) }
    let mac = try legacy(taskID: macID)
    let macReply = try legacy(mac)
    let card = try legacy(taskID: task)
    let other = try legacy(taskID: task)
    let host = try Runtime(root: f.root)
    var cursor: RuntimeConversationCursor?
    var threads: [RuntimeConversation] = []
    while true {
        let reply = try await host.execute(.conversations(after: cursor, limit: 2))
        threads += reply.conversations ?? []
        cursor = reply.cursor
        if reply.more != true { break }
    }
    #expect(Set(threads.map(\.id)) == [phone[0], mac, card, other])
    #expect(threads.first { $0.id == mac }?.latest.id == macReply)
    #expect(threads.first { $0.id == mac }?.legacyTaskIDs == [macID])
    var received: [UUID] = []
    while true {
        let page = try await host.execute(.history(phone[5], after: received.last, event: received.isEmpty ? 0 : 1, limit: 7))
        let next = try #require(page.runs)
        received += next.filter { !$0.events.isEmpty }.map(\.id)
        if page.more != true { break }
    }
    #expect(received == phone)
    let bytes = try Data(contentsOf: f.root.appendingPathComponent("tasks/\(mac).json"))
    #expect(try JSONDecoder().decode(RuntimeRun.self, from: bytes).conversationID == nil)
}

@Test func malformedAncestryDoesNotHideRunsOrCrossAccounts() throws {
    let project = UUID()
    func run(_ parent: UUID?) -> RuntimeRun {
        RuntimeRun(submission: .init(workspace: project, parent: parent, provider: .codex, prompt: "Test"))
    }
    var root = run(nil)
    let child = run(root.id)
    let orphan = run(UUID())
    var switched = run(child.id)
    switched.account = UUID()
    // Make a cycle using the legacy journal format.
    var encoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(root)) as? [String: Any])
    var submission = try #require(encoded["submission"] as? [String: Any])
    submission["parent"] = child.id.uuidString
    encoded["submission"] = submission
    root = try JSONDecoder().decode(RuntimeRun.self, from: JSONSerialization.data(withJSONObject: encoded))
    let input = [child, root, orphan, switched]
    let threads = RuntimeConversation.group(input)
    #expect(threads.count == 3)
    #expect(threads.map(\.id) == RuntimeConversation.group(input.reversed()).map(\.id))
    #expect(Set(threads.flatMap(\.runIDs)) == Set(input.map(\.id)))
}

@Test func delegatedHistoryHonorsTheRequestingDevice() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let device = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(device.id, setup: UUID())
    var run = RuntimeRun(submission: .init(agent: UUID(), provider: .codex, prompt: "Delegate", delegatedBy: UUID()))
    run.phase = .completed
    run.conversationID = UUID()
    try await f.runtime.persist(run)
    let id = try #require(run.conversationID)
    let list = try await f.send(.conversations(after: nil, limit: 3), from: device)
    #expect(list.conversations?.first?.id == id)
    _ = try await f.runtime.execute(.grant(device.id, RuntimePermission.invited))
    let restricted = try await f.send(.conversations(after: list.cursor, limit: 3), from: device)
    #expect(restricted.cursor?.epoch != list.cursor?.epoch)
    #expect(restricted.conversations?.isEmpty == true)
    for alias in [id, run.id] {
        #expect(try await f.send(.history(alias, after: nil, event: 0, limit: 1), from: device).error != nil)
    }
}
