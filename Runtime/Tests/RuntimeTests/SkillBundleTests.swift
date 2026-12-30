import Foundation
import RuntimeProtocol
import Testing
@testable import RuntimeHost

private func bundle(_ text: String, template: String) -> RuntimeSkillBundle {
    .init(files: [
        .init(path: "SKILL.md", data: Data(text.utf8), executable: false),
        .init(path: "templates/hello.txt", data: Data(template.utf8), executable: false),
        .init(path: "scripts/show.sh", data: Data("#!/bin/sh\ncat templates/hello.txt\n".utf8), executable: true)
    ])
}

@Test func skillBundleIsValidatedBeforeAtomicActivationAndCanRollBack() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let mac = RuntimeIdentity()
    _ = try await fixture.runtime.bootstrap(mac.id, setup: UUID())
    let text = "Use scripts/show.sh to display the template."
    var skill = RuntimeResource(name: "demo", kind: .skill, provider: .claude, content: text)
    skill.skillBundle = bundle(text, template: "First")
    let create = RuntimeCommand.editResource(skill.id, replacement: skill, revision: nil)
    let first = try #require(try await fixture.send(create, from: mac).resources?.first)
    #expect(try await fixture.send(create, from: mac).error != nil)
    skill.skillBundle = bundle(text, template: "Second")
    let update = RuntimeCommand.editResource(skill.id, replacement: skill, revision: try first.revision())
    let second = try #require(try await fixture.send(update, from: mac).resources?.first)
    #expect(try second.previousSkillRevision == first.revision())
    #expect(try await fixture.send(update, from: mac).error != nil)
    let rollback = RuntimeCommand.rollbackSkill(skill.id, revision: try second.revision())
    _ = try await fixture.runtime.execute(.grant(mac.id, RuntimePermission.invited))
    #expect(try await fixture.send(rollback, from: mac).error != nil)
    let host = try Runtime(root: fixture.root, providerDirectory: fixture.root)
    let restored = try #require(try await host.execute(rollback).resources?.first)
    #expect(restored.skillBundle == first.skillBundle)
    await #expect(throws: RuntimeFailure.self) { try await host.execute(rollback) }
    let bad = ["../outside.md", "/tmp/file.md", ".env", "script/../../bad.txt", "bin/app", "SKILL.md", "Skill.md"]
    for name in bad {
        var malformed = skill
        malformed.skillBundle = .init(files: [
            .init(path: "SKILL.md", data: Data(text.utf8), executable: false),
            .init(path: name, data: Data("Test".utf8), executable: false)
        ])
        await #expect(throws: RuntimeFailure.self) { try await host.execute(.configure(malformed)) }
    }
    for content in ["Authorization: Bearer placeholder", "http://localhost", String(repeating: "x", count: 530_000)] {
        var malformed = skill
        malformed.skillBundle = bundle(text, template: content)
        await #expect(throws: RuntimeFailure.self) { try await host.execute(.configure(malformed)) }
    }
    #expect(try await host.execute(.resources).resources == [restored])

    // A disposable CLI fixture reads an actual script and template without the Mac.
    let client = fixture.root.appendingPathComponent("claude")
    try """
    #!/bin/sh
    read -r input
    folder=$(printf '%s\\n' "$@" | sed -n 's/^Resolve this skill.* under \\(.*\\)\\.$/\\1/p')
    cd "$folder" || exit 2
    test "$(scripts/show.sh)" = First || exit 3
    echo '{"type":"result","is_error":false}'
    """.write(to: client, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: client.path)
    let agent = RuntimeAgent(id: UUID(), name: "Reader", instructions: "", provider: .claude, model: nil)
    _ = try await host.execute(.saveAgent(agent))
    let submission = RuntimeSubmission(agent: agent.id, provider: .claude, prompt: "Read")
    let job = try #require(try await host.execute(.submit(submission)).runs?.first)
    var phase = job.phase
    for _ in 0..<100 where phase.active {
        try await Task.sleep(for: .milliseconds(30))
        phase = try #require(try await host.execute(.fetch(job.id, after: 0)).runs?.first?.phase)
    }
    #expect(phase == .completed)
    #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("skills-" + job.id.uuidString).path))
}
