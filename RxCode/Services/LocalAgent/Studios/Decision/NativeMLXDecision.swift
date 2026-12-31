import Foundation
import struct RxCodeCore.DecisionRequest

extension NativeMLXInference {
    /// Uses the same segmented prompt and calibration as the GGUF scorer.
    /// Comparing raw yes/no logits is equivalent to comparing their logprobs.
    static func decisionScores(directory: URL, state: String, request: DecisionRequest,
                               readout: DecisionReadout, contextSize: Int) async throws -> [Double] {
        let container = try await load(directory: directory)
        var scorer = DecisionScorer(baseURL: directory, readout: readout, contextSize: contextSize)
        defer { container.stop() }
        scorer.nativeTokenize = { text in
            guard case .tokens(let tokens) = try await container.exchange(.tokenize(text)) else {
                throw DecisionScorer.ScoreError.malformed
            }
            return tokens
        }
        scorer.nativeLogits = { tokens in
            guard case .scores(let scores) = try await container.exchange(.logits(tokens, yes: readout.yesText, no: readout.noText))
            else { throw DecisionScorer.ScoreError.malformed }
            return scores
        }
        return try await scorer.scores(state: state, request: request)
    }
}
