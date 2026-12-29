#if os(macOS)
    import Foundation
    import RuntimeProtocol
    import Testing

    /// Opt-in cross-OS smoke test. The container bootstraps the disposable public
    /// key using its local Unix socket. No private client material leaves macOS.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_LIVE_EXCHANGE"] != nil))
    func appleToLinux() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["RXCODE_LIVE_EXCHANGE"])
        let root = URL(fileURLWithPath: directory)
        let handoff = ProcessInfo.processInfo.environment["RXCODE_HANDOFF"] == "1"
        let phone = RuntimeIdentity()
        if handoff {
            try Data(phone.id.utf8).write(to: root.appendingPathComponent("phone"), options: .atomic)
        }
        let client = RuntimeIdentity()
        try Data(client.id.utf8).write(to: root.appendingPathComponent("public"), options: .atomic)
        let file = root.appendingPathComponent("paired")
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: file.path) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let server = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(
            in: .whitespacesAndNewlines)
        let relayClient = handoff ? phone : client
        let relayURL = try #require(URL(string: "ws://127.0.0.1:38152/ws?pubkey=" + relayClient.id))
        let socket = URLSession.shared.webSocketTask(with: relayURL)
        if !handoff { socket.resume() }
        defer { socket.cancel(with: .goingAway, reason: nil) }
        let deadline = Task {
            try await Task.sleep(for: .seconds(90))
            socket.cancel()
        }
        defer { deadline.cancel() }
        func send(_ command: RuntimeCommand, relay: Bool) async throws -> RuntimeReply {
            let client = relay ? relayClient : client
            let id = UUID()
            let encrypted = try JSONEncoder().encode(
                client.seal(command, to: server, request: id))
            let bytes: Data
            if relay {
                try await socket.send(.data(encrypted))
                switch try await socket.receive() {
                case .data(let data): bytes = data
                case .string(let text): bytes = Data(text.utf8)
                @unknown default: throw URLError(.badServerResponse)
                }
            } else {
                var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:38151/runtime")))
                request.httpMethod = "POST"
                request.httpBody = encrypted
                bytes = try await URLSession.shared.data(for: request).0
            }
            let envelope = try JSONDecoder().decode(RuntimeEnvelope.self, from: bytes)
            #expect(envelope.from == server)
            let packet = try client.open(envelope, as: RuntimeReply.self)
            #expect(packet.id == id)
            return packet.body
        }
        if handoff {
            let workspace = UUID()
            let link = try await send(.link(id: workspace, folder: "demo"), relay: false)
            try #require(link.workspaces?.first?.id == workspace)
            let agent = RuntimeAgent(
                id: UUID(), name: "Reviewer", instructions: "Review the repository.", provider: .opencode, model: nil)
            let saved = try await send(.saveAgent(agent), relay: false)
            try #require(saved.error == nil)
            let task = RuntimeSubmission(
                workspace: workspace, agent: agent.id, provider: .opencode, prompt: "Write proof.txt")
            let first = try await send(.submit(task), relay: false)
            let run = try #require(first.runs?.first?.id)
            let retry = try await send(.submit(task), relay: false)
            #expect(retry.runs?.first?.id == run)
            // No client is sending requests while the agent is requesting access.
            try await Task.sleep(for: .seconds(3))
            socket.resume()
            var approval: RuntimeApproval?
            for _ in 0..<120 {
                let snapshot = try await send(.runs, relay: true)
                try #require(snapshot.runs?.count == 1)
                approval = snapshot.runs?.first?.pending
                if approval != nil { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            let pending = try #require(approval)
            let choice = RuntimeCommand.decide(run, approval: pending.id, allow: true)
            let accepted = try await send(choice, relay: true)
            #expect(accepted.error == nil)
            let duplicate = try await send(choice, relay: true)
            #expect(duplicate.error != nil)
            for _ in 0..<120 {
                let snapshot = try await send(.fetch(run, after: 0), relay: true)
                if snapshot.runs?.first?.phase.active == false { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            let change = try await send(.read(workspace, path: "proof.txt"), relay: true)
            #expect(change.data == Data("approved\n".utf8))
            let recovered = try await send(.fetch(run, after: 0), relay: false)
            #expect(recovered.runs?.first?.phase == .completed)
            #expect(
                recovered.runs?.first?.events.contains { $0.kind == .changes && $0.text.contains("proof.txt") } == true)
            print("Recovered the approved personal agent run and Git change across two identities")
        }
        for relay in [false, true] {
            let result = try await send(.status, relay: relay)
            let status = try #require(result.status)
            print(relay ? "Relay" : "Direct", status.system, status.architecture, status.version)
            let stream = UUID()
            let denied = try await send(.preview(.open(stream, 38153)), relay: relay)
            #expect(denied.error != nil)
            let opened = try await send(.preview(.open(stream, 38152)), relay: relay)
            #expect(opened.error == nil)
            let http = Data("GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
            var bytes = Data()
            for index in 0..<20 {
                let frame = try await send(.preview(.exchange(stream, index, index == 0 ? http : Data())), relay: relay)
                guard let chunk = frame.data else { break }
                bytes.append(chunk)
                if bytes.count >= 12 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(String(decoding: bytes, as: UTF8.self).hasPrefix("HTTP/1.1 200"))
            _ = try await send(.preview(.close(stream)), relay: relay)
            let expired = try await send(.preview(.exchange(stream, 99, Data())), relay: relay)
            #expect(expired.error != nil)
        }
    }

    /// Run with Integration/direct-handoff.sh. Both client keys stay in this process.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_DIRECT_HANDOFF"] != nil))
    func directProjectHandoff() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["RXCODE_DIRECT_HANDOFF"])
        let root = URL(fileURLWithPath: directory)
        let endpoint = try #require(URL(string: "http://127.0.0.1:38151/runtime"))
        let phone = RuntimeIdentity(), mac = RuntimeIdentity()
        func waitForFile(_ name: String) async throws -> URL {
            let file = root.appendingPathComponent(name)
            for _ in 0..<300 {
                if FileManager.default.fileExists(atPath: file.path) { return file }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw RuntimeFailure("Timed out waiting for \(name)")
        }
        try Data(phone.id.utf8).write(to: root.appendingPathComponent("phone"), options: .atomic)
        try Data(mac.id.utf8).write(to: root.appendingPathComponent("public"), options: .atomic)
        let key = try await waitForFile("paired")
        let server = try String(contentsOf: key, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        func send(_ command: RuntimeCommand, from client: RuntimeIdentity) async throws -> RuntimeReply {
            let id = UUID()
            var request = URLRequest(url: endpoint, timeoutInterval: 15)
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(client.seal(command, to: server, request: id))
            let (bytes, response) = try await URLSession.shared.data(for: request)
            try #require((response as? HTTPURLResponse)?.statusCode == 200)
            let envelope = try JSONDecoder().decode(RuntimeEnvelope.self, from: bytes)
            try #require(envelope.from == server)
            let packet = try client.open(envelope, as: RuntimeReply.self)
            try #require(packet.id == id)
            return packet.body
        }
        func wait(_ id: UUID, for phase: RuntimeRun.Phase, from client: RuntimeIdentity) async throws -> RuntimeRun {
            for _ in 0..<100 {
                let result = try await send(.fetch(id, after: 0), from: client)
                let run = try #require(result.runs?.first)
                if run.phase == phase { return run }
                try #require(run.phase.active, "Unexpected \(run.phase) with \(run.events)")
                try await Task.sleep(for: .milliseconds(100))
            }
            throw RuntimeFailure("Timed out waiting for \(phase)")
        }

        let project = UUID(), card = UUID()
        // The entire runtime is disposable and only runs a scripted ACP fixture.
        try #require(try await send(.isolate(false, image: nil), from: mac).error == nil)
        let linked = try await send(.link(id: project, folder: "demo"), from: phone)
        try #require(linked.workspaces?.first?.id == project)
        let start = RuntimeSubmission(workspace: project, provider: .opencode, prompt: "Phone", taskID: card)
        let first = try #require(try await send(.submit(start), from: phone).runs?.first)
        let id = try #require(first.conversationID)
        #expect(id != card && id != first.id && id != start.id)
        #expect(try await send(.submit(start), from: phone).runs?.first?.id == first.id)
        _ = try await wait(first.id, for: .waiting, from: mac)
        let list = try await send(.conversations(after: nil, limit: 10), from: mac)
        #expect(list.conversations?.map(\.id) == [id])
        #expect(list.conversations?.first?.latest.events.isEmpty == true)
        let reading = try await send(.history(id, after: nil, event: 0, limit: 5), from: mac)
        let pending = try #require(reading.runs?.first?.pending)
        #expect(reading.runs?.first?.events.first?.text == "Working")
        let follow = RuntimeSubmission(workspace: project, parent: first.id, provider: .opencode,
                                       prompt: "Mac", taskID: card, conversationID: id)
        #expect(try await send(.submit(follow), from: mac).error != nil)
        let decision = RuntimeCommand.decide(first.id, approval: pending.id, allow: true)
        try #require(try await send(decision, from: mac).error == nil)
        #expect(try await send(decision, from: phone).error != nil)
        _ = try await wait(first.id, for: .completed, from: phone)
        let second = try #require(try await send(.submit(follow), from: mac).runs?.first)
        let stale = RuntimeSubmission(workspace: project, parent: first.id, provider: .opencode,
                                      prompt: "Stale", taskID: card, conversationID: id)
        #expect(try await send(.submit(stale), from: phone).error != nil)
        let waiting = try await wait(second.id, for: .waiting, from: phone)
        let approval = try #require(waiting.pending)
        let answer = RuntimeCommand.decide(second.id, approval: approval.id, allow: true)
        try #require(try await send(answer, from: phone).error == nil)
        _ = try await wait(second.id, for: .completed, from: mac)
        let delta = try await send(.conversations(after: list.cursor, limit: 5), from: phone)
        #expect(delta.conversations?.first?.id == id)
        #expect(delta.conversations?.first?.latest.id == second.id)
        #expect(delta.conversations?.first?.title == "Phone")
        let proof = Data("approved\napproved\n".utf8)
        let info = try await send(.fileMetadata(project, path: "proof.txt"), from: mac)
        let metadata = try #require(info.fileMetadata)
        #expect(metadata.sha256 == proof.runtimeDigest)
        let range = RuntimeCommand.readRange(project, path: "proof.txt", revision: metadata.revision,
                                              offset: 0, count: proof.count)
        #expect(try await send(range, from: phone).data == proof)

        try Data().write(to: root.appendingPathComponent("restart"))
        _ = try await waitForFile("restarted")
        let recovered = try await send(.conversations(after: delta.cursor, limit: 1), from: mac)
        #expect(recovered.cursor?.epoch != delta.cursor?.epoch)
        #expect(recovered.conversations?.first?.runIDs == [first.id, second.id])
        #expect(try await send(.submit(start), from: phone).runs?.first?.id == first.id)
        try #require(try await send(.grant(phone.id, [.projects]), from: mac).error == nil)
        #expect(try await send(.history(id, after: nil, event: 0, limit: 5), from: phone).error != nil)
        #expect(try await send(range, from: phone).data == proof)
        try #require(try await send(.grant(phone.id, []), from: mac).error == nil)
        #expect(try await send(range, from: phone).error != nil)
    }
#endif
