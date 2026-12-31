import Foundation
import RxAgentCore
import RxAgentHarness

/// Model files stay local. Only the prepared request crosses the worker pipe.
nonisolated enum NativeMLXInference {
  static func load(directory: URL) async throws -> MLXWorker {
    try await MLXWorker.start(directory: directory)
  }

  static func generate(
    container: MLXWorker, request: HarnessModelRequest, contextSize: Int,
    continuation: AsyncThrowingStream<HarnessModelChunk, Error>.Continuation,
    onCacheRead: @escaping @Sendable (Int) async -> Void
  ) async throws {
    guard request.messages.allSatisfy({ $0.images.isEmpty }) else {
      throw HarnessModelError.unavailable("Native MLX currently supports text models only. Remove image attachments.")
    }
    let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "RxCode/local-tool-context")
    let request = try LocalModelContext.compact(request, directory: directory)
    let streaming = request.mode == .streaming
    let threshold = streaming && request.messages.filter({ $0.role == .user }).count > 1
        ? HarnessCompactionPolicy.default.threshold(contextWindow: contextSize) : nil
    let command = MLXRequest.generate(
      messages: try JSONSerialization.data(withJSONObject: messages(request), options: .sortedKeys),
      tools: try JSONSerialization.data(withJSONObject: toolSpecs(request), options: .sortedKeys),
      context: contextSize, threshold: threshold, output: request.maxOutputTokens ?? 4096,
      temperature: Float(request.temperature ?? 0.6), streaming: streaming)
    let state = Output()
    let result = try await container.exchange(command) { reply in
      switch reply {
      case .cache(let tokens): state.cached = tokens
      case .text(let text):
        for chunk in state.thinking.feed(text) { continuation.yield(chunk) }
      case .tool(let id, let name, let arguments):
        continuation.yield(.toolCall(HarnessToolCall(id: id, name: name, argumentsJSON: arguments)))
      case .usage(let input, let output, let cached):
        continuation.yield(.usage(UsageInfo(inputTokens: input, outputTokens: output, cacheReadTokens: cached, cacheCreationTokens: 0)))
      default: break
      }
    }
    guard case .finished(let reason) = result else { throw HarnessModelError.malformed("Unexpected MLX reply.") }
    await onCacheRead(state.cached)
    for chunk in state.thinking.finish() { continuation.yield(chunk) }
    continuation.yield(.finished(reason: reason))
  }

  // Only the worker's serial callback mutates this state before exchange returns.
  private final class Output: @unchecked Sendable {
    var thinking = NativeMLXThinkingSplitter()
    var cached = 0
  }

  static func outputBudget(promptTokens: Int, contextSize: Int, requested: Int?) throws -> Int {
    guard promptTokens < contextSize else {
      throw HarnessModelError.contextOverflow(
        "The prompt contains \(promptTokens) tokens; the configured limit is \(contextSize).")
    }
    return min(max(1, requested ?? 4096), contextSize - promptTokens)
  }

  static func messages(_ request: HarnessModelRequest) -> [[String: any Sendable]] {
    var result: [[String: any Sendable]] = []
    if !request.system.isEmpty { result.append(["role": "system", "content": request.system]) }
    for message in request.messages {
      var item: [String: any Sendable] = ["role": message.role.rawValue, "content": message.text]
      if message.role == .tool {
        item["tool_call_id"] = message.toolCallID ?? ""
        item["name"] = message.toolName ?? ""
      }
      if let reasoning = message.reasoning { item["reasoning_content"] = reasoning }
      if !message.toolCalls.isEmpty {
        item["tool_calls"] = message.toolCalls.map { call -> [String: any Sendable] in
          [
            "id": call.id, "type": "function",
            "function": [
              "name": call.name, "arguments": value(call.arguments ?? .object([:])),
            ] as [String: any Sendable],
          ]
        }
      }
      result.append(item)
    }
    return result
  }

  static func toolSpecs(_ request: HarnessModelRequest) -> [[String: any Sendable]] {
    request.tools.map { tool in
      [
        "type": "function",
        "function": [
          "name": tool.name, "description": tool.description, "parameters": value(tool.parameters),
        ] as [String: any Sendable],
      ]
    }
  }

  private static func value(_ json: RxAgentCore.JSONValue) -> any Sendable {
    switch json {
    case .string(let value): value
    case .number(let value): value
    case .bool(let value): value
    case .null: Optional<String>.none
    case .array(let values): values.map(value)
    case .object(let values): values.mapValues(value)
    }
  }
}

nonisolated struct NativeMLXHarnessModel: HarnessModel {
  let manager: LlamaServerManager
  let model: LocalModelInfo
  let modelsRoot: URL
  let contextWindow: Int?

  func send(_ request: HarnessModelRequest) -> AsyncThrowingStream<HarnessModelChunk, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          try await manager.generateNative(
            model: model, modelsRoot: modelsRoot,
            context: contextWindow ?? 8192, request: request, continuation: continuation)
          continuation.finish()
        } catch { continuation.finish(throwing: error) }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }
}

/// Handles reasoning delimiters even when a token chunk splits the delimiter.
nonisolated struct NativeMLXThinkingSplitter {
  private var buffer = ""
  private var thinking = false
  mutating func feed(_ text: String) -> [HarnessModelChunk] {
    buffer += text
    var chunks: [HarnessModelChunk] = []
    while true {
      let tag = thinking ? "</think>" : "<think>"
      if let range = buffer.range(of: tag) {
        let prefix = String(buffer[..<range.lowerBound])
        if !prefix.isEmpty {
          chunks.append(thinking ? .reasoningDelta(prefix) : .textDelta(prefix))
        }
        buffer = String(buffer[range.upperBound...])
        thinking.toggle()
        continue
      }
      let keep =
        (1..<tag.count).reversed().first {
          buffer.count >= $0 && tag.hasPrefix(String(buffer.suffix($0)))
        } ?? 0
      let text = String(buffer.dropLast(keep))
      buffer = String(buffer.suffix(keep))
      if !text.isEmpty { chunks.append(thinking ? .reasoningDelta(text) : .textDelta(text)) }
      return chunks
    }
  }
  mutating func finish() -> [HarnessModelChunk] {
    defer { buffer = "" }
    return buffer.isEmpty ? [] : [thinking ? .reasoningDelta(buffer) : .textDelta(buffer)]
  }
}
