@testable import DAdapterVisionTextEngine
import DInference
@testable import DMLXBackend
import MLX
import MLXLMCommon
import MLXNN
import Testing

@Suite("Qwen reasoning budget")
struct QwenReasoningBudgetTests {
    private func budget(_ limit: Int?, maximum: Int = 9, enabled: Bool = true,
                        initiallyThinking: Bool = true) -> QwenReasoningBudget {
        QwenReasoningBudget(limit: limit, maximum: maximum, enabled: enabled,
            initiallyThinking: initiallyThinking, openID: 4, closeID: 5, closingTokens: [6, 5, 7])
    }

    @Test(arguments: [false, true])
    func suppliedTokensTraverseTheSameDecodeState(layered: Bool) throws {
        try Device.withDefaultDevice(.cpu) {
            let model = CountingModel(layered: layered)
            var receipt = budget(2)
            var iterator = try receipt.iterator(input: LMInput(tokens: MLXArray([Int32(0)])),
                model: model, layered: layered, parameters: .init(maxTokens: 9, temperature: 0))
            var ids: [Int] = []
            var synthetic: [Int] = []
            while let id = try layered ? iterator.nextThrowing() : iterator.next() {
                if receipt.record(id) { synthetic.append(id) }
                ids.append(id)
            }
            #expect(ids == [2, 2, 6, 5, 7, 3, 3, 3, 3])
            #expect(synthetic == [6, 5, 7])
            #expect(model.prepares == 1)
            #expect(model.fed == ids)
            #expect(receipt.reasoningCount == 2)
            #expect(receipt.finalEnd(stopped: "length") == .budget)
        }
    }

    @Test func naturalEndOffUnlimitedAndTruncatedCloser() {
        var natural = budget(3)
        for id in [2, 5, 3, 3] {
            let injected = natural.record(id)
            #expect(!injected)
        }
        #expect(natural.reasoningCount == 1 && natural.finalEnd(stopped: "stop") == .model)

        var off = budget(1, enabled: false, initiallyThinking: false)
        for id in [2, 2, 2] {
            let injected = off.record(id)
            #expect(!injected)
        }
        #expect(off.nextForced == nil && off.reasoningCount == 0 && off.finalEnd(stopped: "stop") == nil)

        var noChannel = budget(1, initiallyThinking: false)
        for id in [2, 2, 3] {
            let injected = noChannel.record(id)
            #expect(!injected)
        }
        #expect(noChannel.reasoningCount == 0 && noChannel.nextForced == nil)
        for limit: Int? in [nil, 4] {
            var unlimited = budget(limit, maximum: 4)
            for id in [2, 2, 2, 2] {
                let injected = unlimited.record(id)
                #expect(!injected)
            }
            #expect(unlimited.finalEnd(stopped: "length") == .notEnded)
        }
        var truncated = budget(0, maximum: 1)
        let injected = truncated.record(6)
        #expect(injected)
        #expect(truncated.finalEnd(stopped: "length") == .notEnded)
        #expect(truncated.finalEnd(stopped: "cancelled") == nil)
    }

    @Test func onlyRawContainsForcedClosure() throws {
        var policy = budget(2)
        var stream = QwenResponseStream(openID: 4, closeID: 5, thinking: true)
        let ids = [2, 2, 6, 5, 7, 3]
        let decode: ([Int]) -> String = { tokens in
            tokens.map { [2: "why", 3: "answer", 5: "</think>", 6: "synthetic", 7: "\n\n"][$0]! }.joined()
        }
        var raw = "", reasoning = "", body = ""
        for index in ids.indices {
            let id = ids[index]
            if case .textPartial(let r, let thought, let answer) =
                try stream.acceptPartial(id, hiddenByBudget: policy.record(id), raw: decode(Array(ids[...index])), decode: decode) {
                raw += r; reasoning += thought; body += answer
            }
        }
        let complete = try stream.finish(raw: raw, stopped: "stop", tools: nil, runID: nil, decode: decode)
        #expect(raw == "whywhysynthetic</think>\n\nanswer")
        #expect(reasoning == "whywhy" && complete.response.reasoningText == reasoning)
        #expect(body == "answer" && complete.response.finalText == body)
    }

    @Test(arguments: [false, true])
    func interruptedLayeredStepRetainsAcceptedReasoning(cancelled: Bool) throws {
        try Device.withDefaultDevice(.cpu) {
            let model = CountingModel(layered: true)
            model.interruptAtForcedToken = cancelled
            var receipt = budget(2)
            var iterator = try receipt.iterator(input: LMInput(tokens: MLXArray([Int32(0)])),
                model: model, layered: true, parameters: .init(maxTokens: 9, temperature: 0))
            var stream = QwenResponseStream(openID: 4, closeID: 5, thinking: true)
            var raw = "", thought = "", body = "", ids: [Int] = []
            let decode: ([Int]) -> String = { $0.map(String.init).joined() }
            do {
                while let id = try iterator.nextThrowing() {
                    ids.append(id)
                    if case .textPartial(let r, let t, let b) = try stream.acceptPartial(id,
                        hiddenByBudget: receipt.record(id), raw: decode(ids), decode: decode) {
                        raw += r; thought += t; body += b
                    }
                }
                Issue.record("Layered decode dropped the interruption")
            } catch is CancellationError {
                #expect(cancelled)
            } catch ReadFailure.interrupted {
                #expect(!cancelled)
            }
            #expect(raw == "22" && thought == "22" && body.isEmpty)
            #expect(receipt.reasoningCount == 2)
            #expect(receipt.finalEnd(stopped: cancelled ? "cancelled" : "error") == nil)
            #expect(model.prepares == 1)
        }
    }

    private enum ReadFailure: Error { case interrupted }

    /// The model changes its logits only after it actually reads the injected
    /// closer. The forced IDs must go through forward(), not just the display.
    private final class CountingModel: Module, ThrowingLanguageModel {
        let layered: Bool
        var prepares = 0
        var fed: [Int] = []
        var interruptAtForcedToken: Bool?
        init(layered: Bool) { self.layered = layered; super.init() }

        func newCache(parameters: GenerateParameters?) -> [any KVCache] { [] }
        private func logits() -> LMOutput {
            var scores = [Float](repeating: 0, count: 8)
            scores[fed.contains(5) ? 3 : 2] = 10
            return LMOutput(logits: MLXArray(scores).reshaped([1, 1, scores.count]))
        }
        func prepare(_ input: LMInput, cache: [any KVCache], windowSize: Int?) throws -> PrepareResult {
            #expect(!layered)
            prepares += 1
            return .logits(logits())
        }
        func prepareThrowing(_ input: LMInput, cache: [any KVCache], windowSize: Int?) throws -> PrepareResult {
            #expect(layered)
            prepares += 1
            return .logits(logits())
        }
        func callAsFunction(_ input: LMInput.Text, cache: [any KVCache]?, state: LMOutput.State?) -> LMOutput {
            #expect(!layered)
            fed.append(input.tokens.item(Int.self))
            return logits()
        }
        func callThrowing(_ input: LMInput.Text, cache: [any KVCache]?, state: LMOutput.State?) throws -> LMOutput {
            #expect(layered)
            if input.tokens.item(Int.self) == 6, let cancelled = interruptAtForcedToken {
                if cancelled { throw CancellationError() }
                throw ReadFailure.interrupted
            }
            fed.append(input.tokens.item(Int.self))
            return logits()
        }
    }
}
