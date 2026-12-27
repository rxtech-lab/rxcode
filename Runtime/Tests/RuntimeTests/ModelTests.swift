import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

extension Fixture {
    func models(_ provider: RuntimeProvider, _ key: RuntimeIdentity) async throws -> [RuntimeModel] {
        for _ in 0..<200 {
            let catalogs = try await send(.status, from: key).status?.models ?? []
            if let catalog = catalogs.first(where: { $0.provider == provider }), !catalog.loading {
                return catalog.models
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw RuntimeFailure("Models did not load")
    }
}

@Test func listsAndSelectsConfigOptionModels() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    // Logs each session, answers a request of its own and groups its models, as current clients do.
    _ = try f.client(
        "opencode",
        #"""
        test "$1" = "acp" || exit 2
        echo start >> "$0.log"
        read -r init
        echo 'not json'
        echo '{"id":1,"result":{}}'
        read -r session
        echo '{"id":9,"method":"fs/read_text_file","params":{}}'
        read -r refused
        case "$refused" in *32601*) ;; *) exit 3 ;; esac
        echo '{"id":2,"result":{"sessionId":"s","configOptions":[{"id":"mode","category":"mode","type":"select","options":[{"value":"plan"}]},{"id":"llm","category":"model","type":"select","currentValue":"a/one","options":[{"value":"a/one","name":"One"},{"name":"Group","options":[{"value":"b/two"},{"value":"a/one"},{"value":"--bad"}]}]}]}}'
        read -r select || exit 0
        echo "$select" >> "$0.log"
        case "$select" in *session*set_config_option*) ;; *) exit 4 ;; esac
        echo '{"id":3,"result":{}}'
        read -r prompt
        echo '{"id":4,"result":{"stopReason":"end_turn"}}'
        """#)
    let key = RuntimeIdentity()
    let limited = RuntimeIdentity()
    for device in [key, limited] { _ = try await f.runtime.bootstrap(device.id, setup: UUID()) }
    _ = try await f.send(.grant(limited.id, [.status]), from: key)
    #expect(try await f.send(.status, from: limited).status?.models == nil)

    let expected = [RuntimeModel(id: "a/one", name: "One"), RuntimeModel(id: "b/two", name: "b/two", group: "Group")]
    #expect(try await f.models(.opencode, key) == expected)
    #expect(try await f.models(.opencode, key) == expected)
    let log = f.root.appendingPathComponent("opencode.log")
    #expect(try String(contentsOf: log, encoding: .utf8) == "start\n")

    let agent = RuntimeAgent(id: UUID(), name: "Test", instructions: "", provider: .opencode, model: "b/two")
    _ = try await f.send(.saveAgent(agent), from: key)
    let request = RuntimeSubmission(agent: agent.id, provider: .opencode, model: "b/two", prompt: "hello")
    let run = try #require(try await f.send(.submit(request), from: key).runs?.first)
    _ = try await f.wait(run.id, for: .completed)
    let sent = try String(contentsOf: log, encoding: .utf8)
    #expect(sent.contains(#""configId":"llm""#))
    #expect(sent.contains(#""value":"b\/two""#))
}

@Test func listsModelsAfterAuthentication() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let provider = RuntimeProvider.acp("demo")
    let file = try f.client(
        "demo",
        """
        read -r init
        echo '{"id":1,"result":{}}'
        read -r session
        echo '{"id":2,"error":{"code":-32000,"message":"Sign in"}}'
        read -r authenticate
        case "$authenticate" in *oauth*) ;; *) exit 3 ;; esac
        echo '{"id":3,"result":{}}'
        read -r session
        echo '{"id":4,"result":{"sessionId":"s","models":{"availableModels":[{"modelId":"pro","name":"Pro"}]}}}'
        read -r end
        """)
    var settings = ClientSettings()
    settings.release = .init(name: "Demo", version: "1.0.0", executable: file, arguments: [], environment: [:])
    try await f.runtime.save(settings, for: provider)
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    #expect(try await f.models(provider, key) == [])

    // Changing the account asks again instead of waiting for the list to expire.
    let account = RuntimeAccount(name: "Work")
    settings.accounts = [account]
    settings.active = account.id
    settings.methods = [account.id.uuidString: "oauth"]
    try await f.runtime.save(settings, for: provider)
    #expect(try await f.models(provider, key) == [RuntimeModel(id: "pro", name: "Pro")])
}

@Test func probeStopsAtItsDeadline() throws {
    let started = Date()
    let probe = ModelProbe(
        executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"], environment: [:],
        directory: FileManager.default.temporaryDirectory, authenticationMethod: nil)
    #expect(probe.run(limit: 0.3) == nil)
    #expect(Date().timeIntervalSince(started) < 10)
}

@Test(arguments: [true, false])
func antigravityListsAndSelectsEffortVariants(native: Bool) async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker()
    let provider = RuntimeProvider.acp("antigravity-acp")
    let file = try f.client("antigravity", """
        case "$*" in
        models)
            echo "Fetching available models..."
            echo "invalid line"
            printf 'neon-high\\tNeon (High)\\nneon-high\\tDuplicate\\n--bad\\tBad\\n'
            exit \(native ? 0 : 1) ;;
        "acp --process-per-session") ;;
        *) exit 2 ;;
        esac
        read -r init
        echo '{"id":1,"result":{}}'
        read -r session
        echo '{"id":2,"result":{"sessionId":"s","configOptions":[{"id":"model","category":"model","type":"select","options":[{"value":"neon","name":"Neon"}]}]}}'
        read -r select || exit 0
        case "$select" in *\(native ? "set_model" : "set_config_option")*) ;; *) exit 3 ;; esac
        echo '{"id":3,"result":{}}'
        read -r prompt
        echo '{"id":4,"result":{"stopReason":"end_turn"}}'
        """)
    try await f.registerAntigravity(file)
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    _ = try await f.send(.account(provider, .add("Work")), from: key)
    let model = native ? RuntimeModel(id: "neon-high", name: "Neon (High)") : RuntimeModel(id: "neon", name: "Neon")
    #expect(try await f.models(provider, key) == [model])
    let commands = f.dockerLog().filter { $0.hasPrefix("run ") }
    #expect(commands.count == (native ? 1 : 2))
    #expect(commands.first?.contains("accounts/acp:antigravity-acp/") == true)
    #expect(commands.first?.hasSuffix("/antigravity models") == true)
    let agent = RuntimeAgent(id: UUID(), name: "Test", instructions: "", provider: provider, model: model.id)
    _ = try await f.send(.saveAgent(agent), from: key)
    let request = RuntimeSubmission(agent: agent.id, provider: provider, model: model.id, prompt: "hello")
    let run = try #require(try await f.send(.submit(request), from: key).runs?.first)
    _ = try await f.wait(run.id, for: .completed)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["RXCODE_TEST_AGY_MODELS"] != nil))
func installedAntigravityModels() throws {
    let path = try #require(ProcessInfo.processInfo.environment["RXCODE_TEST_AGY_MODELS"])
    let probe = ModelProbe(executable: URL(fileURLWithPath: path), arguments: ["acp", "--process-per-session"],
        environment: ProcessInfo.processInfo.environment, directory: FileManager.default.temporaryDirectory,
        authenticationMethod: nil, isAntigravity: true)
    let models = try #require(probe.run())
    #expect(!models.isEmpty)
}

@Test func emptyModelSelectorFallsBackToAdvertisedModels() throws {
    let selector = try #require(ACPModels([
        "configOptions": [["category": "model", "type": "select", "id": "model", "options": []] as [String: Any]],
        "models": ["availableModels": [["modelId": "neon-high", "name": "Neon (High)"]]]
    ]))
    #expect(selector.configID == nil)
    #expect(selector.options == [RuntimeModel(id: "neon-high", name: "Neon (High)")])
}
