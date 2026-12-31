import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

@main
struct Worker {
    static func send(_ reply: MLXReply) throws {
        var data = try JSONEncoder().encode(reply)
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func main() async throws {
        var model: ModelContainer?
        let cache = PromptCache()
        try send(.ready(1))
        while let line = readLine() {
            do {
                let request = try JSONDecoder().decode(MLXRequest.self, from: Data(line.utf8))
                if case .load(let directory) = request {
                    cache.clear()
                    model = try await LLMModelFactory.shared.loadContainer(from: directory, using: LocalTokenizerLoader())
                    try send(.ready(1))
                    continue
                }
                guard let model else { throw CocoaError(.fileNoSuchFile) }
                try await model.perform { context in
                    switch request {
                    case .load: break
                    case .tokenize(let text):
                        try send(.tokens(context.tokenizer.encode(text: text, addSpecialTokens: false)))
                    case .logits(let tokens, let yes, let no):
                        let ids = [yes, no].map { context.tokenizer.encode(text: $0, addSpecialTokens: false) }
                        guard !tokens.isEmpty, ids.allSatisfy({ $0.count == 1 }) else { throw CocoaError(.fileReadCorruptFile) }
                        let output = context.model(MLXArray(tokens).reshaped(1, tokens.count), cache: nil)
                        let logits = output[0, tokens.count - 1]
                        var scores = [Int: Double]()
                        for id in ids.joined() {
                            guard id >= 0, id < logits.size else { throw CocoaError(.fileReadCorruptFile) }
                            scores[id] = Double(logits[id].item(Float.self))
                        }
                        try send(.scores(scores))
                    case .generate(let messages, let tools, let contextSize, let threshold, let output, let temperature, let streaming):
                        let specs = try dictionaries(tools)
                        let input = try await context.processor.prepare(
                            input: UserInput(messages: try dictionaries(messages), tools: specs))
                        let tokens = input.text.tokens.asArray(Int.self)
                        guard tokens.count < contextSize, tokens.count <= (threshold ?? Int.max) else {
                            try send(.overflow(tokens.count))
                            return
                        }
                        let params = GenerateParameters(maxTokens: min(max(1, output), contextSize - tokens.count),
                                                        temperature: temperature)
                        let prompt = streaming ? cache : PromptCache()
                        let reused = prompt.prepare(tokens: tokens)
                        try send(.cache(reused))
                        if prompt.layers.isEmpty { prompt.layers = try context.model.newCache(parameters: params) }
                        let suffix = LMInput(text: .init(tokens: MLXArray(Array(tokens.dropFirst(reused)))))
                        let iterator = try TokenIterator(input: suffix, model: context.model,
                                                         cache: prompt.layers, parameters: params)
                        let (stream, task) = MLXLMCommon.generateTask(promptTokenCount: tokens.count - reused,
                            modelConfiguration: context.configuration, tokenizer: context.tokenizer, iterator: iterator, tools: specs)
                        var reason = "stop"
                        var calledTool = false
                        do {
                            for await event in stream {
                                switch event {
                                case .chunk(let text): try send(.text(text))
                                case .toolCall(let call):
                                    calledTool = true
                                    let data = try JSONEncoder().encode(call.function.arguments)
                                    try send(.tool(id: call.id ?? "call_\(UUID())", name: call.function.name,
                                                   arguments: String(decoding: data, as: UTF8.self)))
                                case .rejectedToolCall: throw CocoaError(.fileReadCorruptFile)
                                case .info(let info):
                                    try send(.usage(input: tokens.count, output: info.generationTokenCount, cached: reused))
                                    switch info.stopReason {
                                    case .length: reason = "length"
                                    case .cancelled: throw CancellationError()
                                    case .stop: break
                                    }
                                }
                            }
                        } catch {
                            task.cancel()
                            await task.value
                            throw error
                        }
                        await task.value
                        prompt.retainPrompt(tokens)
                        try send(.finished(calledTool ? "tool_calls" : reason))
                    }
                }
            } catch {
                cache.clear()
                try send(.failure(error.localizedDescription))
            }
            Memory.clearCache()
        }
    }

    // JSONSerialization returns Foundation containers. Copy them into Sendable Swift values.
    private static func dictionaries(_ data: Data) throws -> [[String: any Sendable]] {
        func copy(_ value: Any) throws -> any Sendable {
            switch value {
            case let dictionary as [String: Any]: return try dictionary.mapValues(copy)
            case let array as [Any]: return try array.map(copy)
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
                return number.doubleValue
            case let string as String: return string
            case is NSNull: return Optional<String>.none as any Sendable
            default: throw CocoaError(.fileReadCorruptFile)
            }
        }
        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try items.map { try $0.mapValues(copy) }
    }
}

nonisolated final class PromptCache: @unchecked Sendable {
  var layers: [any KVCache] = []
  private var tokens: [Int] = []

  func prepare(tokens incoming: [Int]) -> Int {
    let count = NativeMLXPromptCache.reusablePrefix(cached: tokens, incoming: incoming)
    guard count > 0, rewind(to: count) else {
      clear()
      return 0
    }
    tokens = Array(tokens.prefix(count))
    return count
  }

  func retainPrompt(_ prompt: [Int]) {
    // Generated tokens are not reconstructed from decoded text: tokenization
    // can differ. Keep only the exact input tokens represented by the cache.
    guard rewind(to: prompt.count) else {
      clear()
      return
    }
    tokens = prompt
  }

  private func rewind(to count: Int) -> Bool {
    guard !layers.isEmpty, layers.allSatisfy({ $0.isTrimmable && $0.offset >= count }) else {
      return false
    }
    for layer in layers {
      let removed = layer.offset - count
      guard layer.trim(removed) == removed, layer.offset == count else { return false }
    }
    return true
  }

  func clear() {
    layers = []
    tokens = []
  }
}

nonisolated private struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
  func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
    LocalTokenizer(upstream: try await AutoTokenizer.from(modelFolder: directory))
  }
}

nonisolated private struct LocalTokenizer: MLXLMCommon.Tokenizer {
  let upstream: any Tokenizers.Tokenizer
  func encode(text: String, addSpecialTokens: Bool) -> [Int] {
    upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
  }
  func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
    upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
  }
  func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
  func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
  var bosToken: String? { upstream.bosToken }
  var eosToken: String? { upstream.eosToken }
  var unknownToken: String? { upstream.unknownToken }
  func applyChatTemplate(
    messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
    additionalContext: [String: any Sendable]?
  ) throws -> [Int] {
    do {
      return try upstream.applyChatTemplate(
        messages: messages, tools: tools, additionalContext: additionalContext)
    } catch Tokenizers.TokenizerError.missingChatTemplate {
      throw MLXLMCommon.TokenizerError.missingChatTemplate
    }
  }
}
