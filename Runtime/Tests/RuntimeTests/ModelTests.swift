import Foundation
import RuntimeProtocol
import Testing

@testable import RuntimeHost

@Test func catalogCachesForOneHourAndKeepsLastGoodModelsDuringRetries() {
    let start = Date(timeIntervalSince1970: 1_000)
    let models = [RuntimeModel(id: "a", name: "A")]
    var catalog = ModelCatalog(source: "client")
    #expect(catalog.needsProbe(at: start))
    catalog.probe = UUID()
    #expect(!catalog.needsProbe(at: start))
    catalog.finish(.success(models), at: start)
    #expect(!catalog.needsProbe(at: start.addingTimeInterval(3_599)))
    #expect(catalog.needsProbe(at: start.addingTimeInterval(3_600)))
    for failure: ModelProbeResult in [.failure(.unavailable), .success([]), .failure(.signInRequired)] {
        let now = catalog.expires
        catalog.finish(failure, at: now)
        #expect(catalog.models == models)
        #expect(catalog.requiresSignIn == (failure == .failure(.signInRequired)))
        #expect(!catalog.needsProbe(at: now.addingTimeInterval(59)))
        #expect(catalog.needsProbe(at: now.addingTimeInterval(60)))
    }
    catalog.finish(.success(models), at: catalog.expires)
    #expect(!catalog.requiresSignIn)
}

extension Fixture {
    func models(_ provider: RuntimeProvider, _ key: RuntimeIdentity) async throws -> [RuntimeModel] {
        try await modelCatalog(provider, key).models
    }

    func modelCatalog(_ provider: RuntimeProvider, _ key: RuntimeIdentity) async throws -> RuntimeModelCatalog {
        for _ in 0..<200 {
            let catalogs = try await send(.status, from: key).status?.models ?? []
            if let catalog = catalogs.first(where: { $0.provider == provider }), !catalog.loading {
                return catalog
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw RuntimeFailure("Models did not load")
    }
}

@Test func codexListsAllPagesForTheActiveAccount() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker()
    _ = try f.client(
        "codex",
        #"""
        test "$*" = "app-server --listen stdio://" || exit 2
        read -r init
        case "$init" in *initialize*clientInfo*|*clientInfo*initialize*) ;; *) exit 3 ;; esac
        echo '{"id":1,"result":{}}'
        read -r ready
        case "$ready" in *initialized*) ;; *) exit 4 ;; esac
        read -r first
        case "$first" in *model*list*) ;; *) exit 5 ;; esac
        echo '{"method":"account/updated"}'
        echo '{"id":2,"result":{"data":[{"id":"terra","displayName":"Terra"},{"id":"internal","hidden":true},{"id":"-invalid"}],"nextCursor":"page-2"}}'
        read -r second
        case "$second" in *page-2*) ;; *) exit 6 ;; esac
        echo '{"id":3,"result":{"data":[{"id":"terra"},{"id":"mini"}],"nextCursor":null}}'
        """#)
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    _ = try await f.send(.account(.codex, .add("Work")), from: key)
    let expected = [RuntimeModel(id: "terra", name: "Terra"), RuntimeModel(id: "mini", name: "mini")]
    #expect(try await f.models(.codex, key) == expected)
    #expect(try await f.models(.codex, key) == expected)
    let commands = f.dockerLog().filter { $0.hasPrefix("run ") }
    #expect(commands.count == 1)
    #expect(commands.first?.contains("accounts/codex/") == true)
    #expect(commands.first?.contains("model-probes/codex/") == true)
}

@Test func claudeListsModelsFromInitializeWithoutAPrompt() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    _ = try f.client(
        "claude",
        #"""
        case "$*" in *--input-format*stream-json*--output-format*stream-json*--strict-mcp-config*) ;; *) exit 2 ;; esac
        read -r init
        case "$init" in *control_request*) ;; *) exit 3 ;; esac
        case "$init" in *initialize*) ;; *) exit 4 ;; esac
        case "$init" in *rxcode-models*) ;; *) exit 5 ;; esac
        echo '{"type":"control_response","response":{"request_id":"other","response":{"models":[]}}}'
        echo '{"type":"control_response","response":{"request_id":"rxcode-models","response":{"models":[{"value":"default"},{"value":"opus","displayName":"Opus"},{"value":"opus"},{"value":"sonnet"},{"value":"--bad"}]}}}'
        """#)
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    let expected = [RuntimeModel(id: "opus", name: "Opus"), RuntimeModel(id: "sonnet", name: "sonnet")]
    #expect(try await f.models(.claude, key) == expected)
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
        \#(Fixture.rpcReply)
        read -r init
        echo 'not json'
        rpc_reply "$init" '{}'
        read -r session
        echo '{"id":9,"method":"fs/read_text_file","params":{}}'
        read -r refused
        case "$refused" in *32601*) ;; *) exit 3 ;; esac
        rpc_reply "$session" '{"sessionId":"s","configOptions":[{"id":"mode","category":"mode","type":"select","options":[{"value":"plan"}]},{"id":"llm","category":"model","type":"select","currentValue":"a/one","options":[{"value":"a/one","name":"One"},{"name":"Group","options":[{"value":"b/two"},{"value":"a/one"},{"value":"--bad"}]}]}]}'
        read -r select || exit 0
        echo "$select" >> "$0.log"
        case "$select" in *session*set_config_option*) ;; *) exit 4 ;; esac
        rpc_reply "$select" '{}'
        read -r prompt
        rpc_reply "$prompt" '{"stopReason":"end_turn"}'
        """#)
    let key = RuntimeIdentity()
    let limited = RuntimeIdentity()
    for device in [key, limited] { _ = try await f.runtime.bootstrap(device.id, setup: UUID()) }
    _ = try await f.send(.grant(limited.id, [.status]), from: key)
    #expect(try await f.send(.status, from: limited).status?.models == nil)
    #expect(try await f.send(.refreshModels(.opencode), from: limited).error != nil)

    let expected = [RuntimeModel(id: "a/one", name: "One"), RuntimeModel(id: "b/two", name: "b/two", group: "Group")]
    #expect(try await f.models(.opencode, key) == expected)
    #expect(try await f.models(.opencode, key) == expected)
    let log = f.root.appendingPathComponent("opencode.log")
    #expect(try String(contentsOf: log, encoding: .utf8) == "start\n")
    let refreshed = try #require(try await f.send(.refreshModels(.opencode), from: key).status)
    #expect(refreshed.allows(.modelRefresh))
    #expect(refreshed.models?.first?.loading == true)
    #expect(refreshed.models?.first?.models == expected)
    #expect(try await f.models(.opencode, key) == expected)
    #expect(try String(contentsOf: log, encoding: .utf8) == "start\nstart\n")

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
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r session
        rpc_reply "$session" '{"code":-32000,"message":"Sign in"}' error
        read -r authenticate
        case "$authenticate" in *oauth*) ;; *) exit 3 ;; esac
        rpc_reply "$authenticate" '{}'
        read -r session
        rpc_reply "$session" '{"sessionId":"s","models":{"availableModels":[{"modelId":"pro","name":"Pro"}]}}'
        read -r end
        """)
    var settings = ClientSettings()
    settings.release = .init(name: "Demo", version: "1.0.0", executable: file, arguments: [], environment: [:])
    try await f.runtime.save(settings, for: provider)
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    #expect(try await f.modelCatalog(provider, key).requiresSignIn == true)

    // Changing the account asks again instead of waiting for the list to expire.
    let account = RuntimeAccount(name: "Work")
    settings.accounts = [account]
    settings.active = account.id
    settings.methods = [account.id.uuidString: "oauth"]
    try await f.runtime.save(settings, for: provider)
    #expect(try await f.models(provider, key) == [RuntimeModel(id: "pro", name: "Pro")])
    #expect(try await f.modelCatalog(provider, key).requiresSignIn == false)
}

@Test func isolatedAntigravityReportsSignInEvenWhenSetupSucceeded() async throws {
    let f = try Fixture(isolated: true)
    defer { f.cleanup() }
    try f.docker()
    let provider = RuntimeProvider.acp("antigravity-acp")
    let file = try f.client("antigravity", """
        if [ "$1" = models ]; then
            if [ -f "$0.ready" ]; then printf 'neon\\tNeon\\n'; exit 0; fi
            echo 'Error: Please sign in to view available models.' >&2
            exit 1
        fi
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r session
        rpc_reply "$session" '{"code":-32000,"message":"Authentication required: private details"}' error
        """)
    try await f.registerAntigravity(file)
    var settings = await f.runtime.settings(provider)
    settings.configured.insert("default")
    try await f.runtime.save(settings, for: provider)
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    let catalog = try await f.modelCatalog(provider, key)
    #expect(catalog.models.isEmpty)
    #expect(catalog.requiresSignIn == true)
    #expect(!String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self).contains("private details"))
    try Data().write(to: file.appendingPathExtension("ready"))
    _ = try await f.send(.refreshModels(provider), from: key)
    let refreshed = try await f.modelCatalog(provider, key)
    #expect(refreshed.requiresSignIn == false)
    #expect(refreshed.models.map(\.id) == ["neon"])
}

@Test func olderModelCatalogsHaveUnknownSignInStatus() throws {
    let payload = Data(#"{"provider":"acp:antigravity-acp","models":[],"loading":false}"#.utf8)
    let catalog = try JSONDecoder().decode(RuntimeModelCatalog.self, from: payload)
    #expect(catalog.requiresSignIn == nil)
}

@Test func nativeModelSignInRequiresAnExplicitAuthenticationError() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    _ = try f.client("codex", #"""
        read -r init
        echo '{"id":1,"result":{}}'
        read -r ready
        read -r list
        echo '{"id":2,"error":{"code":-32000,"message":"Server busy"}}'
        """#)
    _ = try f.client("claude", #"""
        read -r init
        echo '{"type":"control_response","response":{"request_id":"rxcode-models","subtype":"error","error":"Not logged in. Please run /login"}}'
        """#)
    let key = RuntimeIdentity()
    _ = try await f.runtime.bootstrap(key.id, setup: UUID())
    #expect(try await f.modelCatalog(.codex, key).requiresSignIn == false)
    #expect(try await f.modelCatalog(.claude, key).requiresSignIn == true)
}

@Test func probeStopsAtItsDeadline() throws {
    let started = Date()
    let probe = ModelProbe(
        provider: .acp("test"), executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"], environment: [:],
        directory: FileManager.default.temporaryDirectory, authenticationMethod: nil)
    #expect(probe.run(limit: 0.3) == .failure(.unavailable))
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
        \(Fixture.rpcReply)
        read -r init
        rpc_reply "$init" '{}'
        read -r session
        rpc_reply "$session" '{"sessionId":"s","configOptions":[{"id":"model","category":"model","type":"select","options":[{"value":"neon","name":"Neon"}]}]}'
        read -r select || exit 0
        case "$select" in *\(native ? "set_model" : "set_config_option")*) ;; *) exit 3 ;; esac
        rpc_reply "$select" '{}'
        read -r prompt
        rpc_reply "$prompt" '{"stopReason":"end_turn"}'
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
    let probe = ModelProbe(
        provider: .acp("antigravity"), executable: URL(fileURLWithPath: path), arguments: ["acp", "--process-per-session"],
        environment: ProcessInfo.processInfo.environment, directory: FileManager.default.temporaryDirectory,
        authenticationMethod: nil)
    let models = try probe.run().get()
    #expect(!models.isEmpty)
}

@Test func unclassifiedModelSelectorUsesItsID() throws {
    let selector = try #require(ACPModels([
        "configOptions": [["id": "model", "type": "select", "options": [["value": "fast"]]] as [String: Any]]
    ]))
    #expect(selector.configID == "model")
    #expect(selector.options == [RuntimeModel(id: "fast", name: "fast")])
}

@Test(arguments: [true, false])
func emptyModelSelectorFallsBackToAdvertisedModels(grouped: Bool) throws {
    let options: [[String: Any]] = grouped ? [["name": "Empty", "options": []]] : []
    let selector = try #require(ACPModels([
        "configOptions": [["category": "model", "type": "select", "id": "model", "options": options] as [String: Any]],
        "models": ["availableModels": [["modelId": "neon-high", "name": "Neon (High)"]]]
    ]))
    #expect(selector.configID == nil)
    #expect(selector.options == [RuntimeModel(id: "neon-high", name: "Neon (High)")])
}
