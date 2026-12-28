import DMLXBackend
import DInference
import Foundation
import MLX
import MLXLMCommon
import MLXNN

/// One copy follows the producer and one follows the accepted stream. Neither
/// crosses a task boundary. Only tokens actually delivered reach the receipt.
struct QwenReasoningBudget {
    static let closingPrefix = "\n\nConsidering the limited time by the user, I have to give the solution based on the thinking directly now.\n"
    let limit: Int?
    let canIntervene: Bool
    let openID: Int
    let closeID: Int
    let closingTokens: [Int]
    private(set) var inReasoning: Bool
    private(set) var reasoningCount = 0
    private(set) var end: TextReasoningEnd?
    private var injectedCount = 0
    #if DEBUG
    // Diagnostic positions only. Never store token payloads or prompts.
    private var delivered = 0
    private(set) var boundaries: [String] = []
    #endif

    init(limit: Int?, maximum: Int, enabled: Bool, initiallyThinking: Bool,
         openID: Int, closeID: Int, closingTokens: [Int]) {
        self.limit = limit
        self.canIntervene = enabled && limit.map { $0 < maximum } == true
        self.inReasoning = initiallyThinking
        self.openID = openID
        self.closeID = closeID
        self.closingTokens = closingTokens
    }

    var nextForced: Int? {
        guard canIntervene, let limit, reasoningCount >= limit,
              (inReasoning && end == nil) || injectedCount > 0,
              injectedCount < closingTokens.count else { return nil }
        return closingTokens[injectedCount]
    }

    /// Returns true only for the exact injected range, including its outer
    /// whitespace. Identical text spontaneously emitted by a model stays visible.
    @discardableResult
    mutating func record(_ id: Int) -> Bool {
        #if DEBUG
        if boundaries.count < 16, id == closeID || id == openID {
            let source = nextForced == id ? "budget" : "model"
            boundaries.append("\(delivered):\(id == closeID ? "end" : "start"):\(source)")
        }
        delivered += 1
        #endif
        if nextForced == id {
            injectedCount += 1
            if id == closeID { inReasoning = false; end = .budget }
            return true
        }
        if id == openID {
            inReasoning = true
        } else if id == closeID {
            if inReasoning { end = .model }
            inReasoning = false
        } else if inReasoning {
            reasoningCount += 1
        }
        return false
    }

    func finalEnd(stopped: String) -> TextReasoningEnd? {
        if inReasoning && stopped == "length" { return .notEnded }
        return end
    }

    static func forRequest(_ input: TextRequest, prepared: LMInput, tokenizer: any MLXLMCommon.Tokenizer) throws -> Self {
        guard let openID = tokenizer.convertTokenToId("<think>"),
              let closeID = tokenizer.convertTokenToId("</think>") else {
            throw InferenceFailure.invalidRequest("Qwen tokenizer is missing required response-channel tokens.")
        }
        let requested = input.thinkingBudgetTokens
        let limit = requested.map { TextRequest.effectiveThinkingBudget($0, maxTokens: input.maxTokens) }
        let enabled = input.thinking?.enableThinking ?? true
        // Inspect the rendered, tokenized generation boundary. Earlier history
        // can contain reasoning delimiters even when this turn starts in prose.
        let flat = prepared.text.tokens.reshaped([-1])
        let tail = flat[max(0, flat.size - 8)...].asArray(Int.self)
        let initiallyThinking = tokenizer.decode(tokenIds: tail)
            .trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("<think>")
        var closingTokens = [Int]()
        if enabled, let limit, limit < input.maxTokens {
            closingTokens = tokenizer.encode(text: closingPrefix, addSpecialTokens: false)
                + [closeID] + tokenizer.encode(text: "\n\n", addSpecialTokens: false)
            guard tokenizer.decode(tokenIds: closingTokens) == closingPrefix + "</think>\n\n" else {
                throw InferenceFailure.invalidRequest("Qwen tokenizer cannot reproduce its reasoning boundary.")
            }
        }
        return Self(limit: limit, maximum: input.maxTokens, enabled: enabled,
                    initiallyThinking: initiallyThinking, openID: openID,
                    closeID: closeID, closingTokens: closingTokens)
    }

    func iterator(input: LMInput, model: any LanguageModel, layered: Bool,
                  parameters: GenerateParameters) throws -> TokenIterator {
        if !canIntervene {
            if layered { return try TokenIterator(throwingInput: input,
                model: Self.throwingModel(model), parameters: parameters) }
            return try TokenIterator(input: input, model: model, parameters: parameters)
        }
        // This overload retains the original KV cache and processor for every
        // token. D uses the model's original unquantized KV cache on this route.
        let active: any LanguageModel
        if layered { active = try QwenLayeredPrefill(Self.throwingModel(model)) }
        else { active = model }
        return try TokenIterator(input: input, model: active, cache: model.newCache(parameters: parameters),
            processor: parameters.processor(), sampler: QwenReasoningSampler(base: parameters.sampler(), budget: self),
            prefillStepSize: parameters.prefillStepSize, maxTokens: parameters.maxTokens)
    }

    private static func throwingModel(_ model: any LanguageModel) throws -> any ThrowingLanguageModel {
        guard let model = model as? any ThrowingLanguageModel else {
            throw InferenceFailure.backendFailed("Layered model lacks throwing decode support.")
        }
        return model
    }
}

/// The iterator calls didSample on its existing processor for both sampled and
/// supplied IDs, so the generated-only presence history includes both.
private final class QwenReasoningSampler: LogitSampler {
    let base: any LogitSampler
    var budget: QwenReasoningBudget
    private var previousSample: MLXArray?

    init(base: any LogitSampler, budget: QwenReasoningBudget) {
        self.base = base
        self.budget = budget
    }

    func sample(logits: MLXArray) -> MLXArray {
        if let previousSample {
            // The iterator already scheduled evaluation of this ID. Observe it
            // before deciding the next ID; do not serialize prefill on a CPU read.
            budget.record(previousSample.item(Int.self))
            self.previousSample = nil
        }
        if let forced = budget.nextForced {
            // Materialize the forward step even though no random draw depends
            // on its logits. Do not let a chain of lazy KV writes accumulate.
            eval(logits)
            budget.record(forced)
            return MLXArray([Int32(forced)])
        }
        let sampled = base.sample(logits: logits)
        // Once the closing sequence finished there is no need for an extra
        // scalar read before the producer's normal completed-token boundary.
        if budget.end == nil { previousSample = sampled }
        return sampled
    }
}

/// MLX exposes custom sampling on the normal initializer only. Route its
/// *throwing* prefill through the actual layered model and return logits, so
/// it never enters the resident remainder path. The producer continues with
/// nextThrowing and forwards all I/O errors; no weights or cache are copied.
private final class QwenLayeredPrefill: Module, ThrowingLanguageModel {
    let base: any ThrowingLanguageModel
    init(_ base: any ThrowingLanguageModel) { self.base = base; super.init() }

    func newCache(parameters: GenerateParameters?) -> [any KVCache] {
        base.newCache(parameters: parameters)
    }

    func prepare(_ input: LMInput, cache: [any KVCache], windowSize: Int?) throws -> PrepareResult {
        try prepareThrowing(input, cache: cache, windowSize: windowSize)
    }

    func prepareThrowing(_ input: LMInput, cache: [any KVCache], windowSize: Int?) throws -> PrepareResult {
        switch try base.prepareThrowing(input, cache: cache, windowSize: windowSize) {
        case .logits(let output): return .logits(output)
        case .tokens(let remaining):
            return try withPreparedCache(cache, lengths: remaining.sequenceLengths) {
                .logits(try base.callThrowing(remaining[text: .newAxis], cache: cache.isEmpty ? nil : cache, state: nil))
            }
        }
    }

    func callThrowing(_ input: LMInput.Text, cache: [any KVCache]?, state: LMOutput.State?) throws -> LMOutput {
        try base.callThrowing(input, cache: cache, state: state)
    }
}
