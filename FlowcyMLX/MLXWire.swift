import Foundation

/// Protocol 1. One request at a time over private pipes. stdout is reserved for replies.
nonisolated enum MLXRequest: Codable, Sendable {
    case load(directory: URL)
    case tokenize(String)
    case logits([Int], yes: String, no: String)
    case generate(messages: Data, tools: Data, context: Int, threshold: Int?,
                  output: Int, temperature: Float, streaming: Bool)
}

nonisolated enum MLXReply: Codable, Sendable {
    case ready(Int)
    case tokens([Int])
    case scores([Int: Double])
    case cache(Int)
    case text(String)
    case tool(id: String, name: String, arguments: String)
    case usage(input: Int, output: Int, cached: Int)
    case finished(String)
    case overflow(Int)
    case failure(String)
}

nonisolated enum NativeMLXPromptCache {
    static func reusablePrefix(cached: [Int], incoming: [Int]) -> Int {
        min(zip(cached, incoming).prefix { $0 == $1 }.count, max(0, incoming.count - 1))
    }
}
