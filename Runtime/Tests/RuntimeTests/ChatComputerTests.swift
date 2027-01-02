import Foundation
import Testing

@testable import RuntimeProtocol

private func computer(_ tools: [ComputerTool] = ComputerTool.allCases, in directory: URL) -> ChatComputer {
    ChatComputer(tools: tools) { .computer(in: directory) }
}

private func temporary() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-computer-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func filesNeverReachAGroup() {
    let all = ComputerAccess(commands: true, files: true)
    #expect(all.tools(group: true) == [.run])
    #expect(all.tools(group: false) == [.run, .read, .write, .list])
    #expect(ComputerAccess(commands: false, files: true).tools(group: true).isEmpty)
    #expect(ComputerAccess.none.tools(group: false).isEmpty)
}

@Test func computerToolsReadWriteAndRunWithoutTreatingPathsAsCode() async throws {
    let directory = try temporary()
    defer { try? FileManager.default.removeItem(at: directory) }
    let computer = computer(in: directory)
    defer { computer.close() }
    let odd = "-n $(touch hacked) 'x'.txt"
    #expect(try await computer.call("computer_write_file", ["path": odd, "content": "hello\n"]) == "Saved.")
    #expect(try await computer.call("computer_read_file", ["path": odd]) == "hello")
    #expect(try await computer.call("computer_write_file", ["path": "a/b/c.txt", "content": "deep"]) == "Saved.")
    #expect(try await computer.call("computer_list_files", ["path": "a/b"]).contains("c.txt"))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("hacked").path))
    #expect(try await computer.call("computer_run", ["command": "cat a/b/c.txt; echo oops >&2; exit 3"]) == "deepoops\n[Exit code 3]")
    let long = try await computer.call("computer_run", ["command": "head -c 200000 /dev/zero | tr '\\0' x"])
    #expect(long.utf8.count < 41_000 && long.hasSuffix("[The rest is left out.]"))
    // A program that stays in the background doesn't hold up the answer.
    let started = Date()
    #expect(try await computer.call("computer_run", ["command": "sleep 20 & echo done"]) == "done")
    #expect(Date().timeIntervalSince(started) < 10)
}

/// The output is written just before the exit, around the time the reader looks up from waiting for it.
@Test func theLastOutputBeforeTheExitIsNeverLost() async throws {
    let lost = await withTaskGroup(of: Bool.self) { group in
        for index in 0..<100 {
            group.addTask {
                let pause = String(format: "%.4f", 0.085 + Double(index % 40) * 0.0005)
                return await ChatComputer.execute(["/bin/sh", "-c", "sleep \(pause); echo done"], limit: 30).text != "done"
            }
        }
        return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
    #expect(lost == 0)
}

@Test func computerToolsRefuseWhatWasNotAllowedAndEndWithTheTurn() async throws {
    let directory = try temporary()
    defer { try? FileManager.default.removeItem(at: directory) }
    let reader = computer([.read], in: directory)
    await #expect(throws: ChatComputer.Failure.self) { try await reader.call("computer_run", ["command": "true"]) }
    await #expect(throws: ChatComputer.Failure.self) { try await reader.call("computer_read_file", [:]) }
    let worker = computer(in: directory)
    let running = Task { try await worker.call("computer_run", ["command": "sleep 2; touch late"]) }
    try await Task.sleep(for: .milliseconds(700))
    worker.close()
    await #expect(throws: ChatComputer.Failure.self) { try await running.value }
    await #expect(throws: ChatComputer.Failure.self) { try await worker.call("computer_run", ["command": "true"]) }
    try await Task.sleep(for: .seconds(2))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("late").path))
}

@Test func aMissingContainerNeverFallsBackToTheComputer() async throws {
    let broken = ChatComputer(tools: [.run]) { throw ChatComputer.Failure(ChatComputer.noContainer) }
    await #expect(throws: ChatComputer.Failure.self) { try await broken.call("computer_run", ["command": "true"]) }
    let slow = ChatComputer(tools: [.run], patience: .milliseconds(50)) {
        try await Task.sleep(for: .seconds(30))
        return .computer(in: URL(fileURLWithPath: "/"))
    }
    do {
        _ = try await slow.call("computer_run", ["command": "true"])
        Issue.record("The command ran")
    } catch let error as ChatComputer.Failure { #expect(error.message == ChatComputer.preparing) }
    slow.close()
}

/// Group containers get no mount, no network and no extra rights, whatever the client.
@Test func groupContainersStartClosed() {
    let apple = ChatComputer.Box.apple("/usr/local/bin/container", image: "image", name: "box").start
    let docker = ChatComputer.Box.docker(URL(fileURLWithPath: "/usr/bin/docker"), image: "image", user: "1:1", name: "box", label: "a=b").start
    #expect(apple.contains("none") && apple.contains("--no-dns") && docker.contains("--network=none"))
    for start in [apple, docker] {
        #expect(!start.contains { ["--mount", "--volume", "-v", "--ssh", "--env", "--publish"].contains($0) })
        #expect(start.contains("--rm") && start.contains { $0.hasPrefix("--cap-drop") })
        #expect(start.suffix(3) == ["image", "sleep", "900"])
    }
}

#if os(macOS)
/// Needs Apple container and a local image: FLOWCY_CONTAINER_IMAGE=node:22-alpine swift test
@Test(.enabled(if: ProcessInfo.processInfo.environment["FLOWCY_CONTAINER_IMAGE"] != nil))
func appleContainerKeepsAGroupAwayFromThisMac() async throws {
    let image = ProcessInfo.processInfo.environment["FLOWCY_CONTAINER_IMAGE"] ?? ""
    let name = "flowcy-chat-test-" + UUID().uuidString.lowercased()
    let tool = "/usr/local/bin/container"
    let box = ChatComputer(tools: [.run]) { try await ChatComputer.Box.apple(tool, image: image, name: name).open() }
    #expect(try await box.call("computer_run", ["command": "uname -s; ls /Users"]).hasPrefix("Linux"))
    #expect(try await box.call("computer_run", ["command": "ls -d /Users /Volumes 2>/dev/null; true"]) == "[No output]")
    #expect(try await box.call("computer_run", ["command": "tail -n +3 /proc/net/dev | grep -v lo: | wc -l"]) == "0")
    #expect(try await box.call("computer_run", ["command": "echo kept > note"]) == "[No output]")
    #expect(try await box.call("computer_run", ["command": "cat note"]) == "kept")
    box.close()
    for _ in 0..<50 where await ChatComputer.execute([tool, "list", "--all"], limit: 10).text.contains(name) {
        try await Task.sleep(for: .milliseconds(200))
    }
    #expect(await !ChatComputer.execute([tool, "list", "--all"], limit: 10).text.contains(name))
}
#endif
