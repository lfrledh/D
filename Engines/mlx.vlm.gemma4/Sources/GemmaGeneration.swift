import DInference
import DMLXBackend
import Foundation
import MLX
import MLXLMCommon

// The two media delimiters excluded by this revision's generation_config.json.
private struct TextSampler: LogitSampler {
    let base: any LogitSampler

    func sample(logits: MLXArray) -> MLXArray {
        let masked = logits
        masked[0..., 258882..<258884] = MLXArray(-Float.infinity, dtype: logits.dtype)
        return base.sample(logits: masked)
    }
}

/// Accumulate token IDs separately. In particular the model's channel header
/// cannot escape into the final answer when it arrives over multiple tokens.
struct GemmaChannels {
    let open, close: Int
    private(set) var raw = [Int]()
    private(set) var thought = [Int]()
    private(set) var body = [Int]()
    private(set) var started = false
    private(set) var closed = false
    private(set) var malformed = false
    private let header = "thought\n"

    init(open: Int, close: Int) { self.open = open; self.close = close }

    mutating func push(_ id: Int, control: Bool = false, decode: ([Int]) -> String) {
        raw.append(id)
        switch id {
        case open:
            guard !started, body.isEmpty else { malformed = true; return }
            started = true
        case close:
            guard started, !closed, decode(thought).hasPrefix(header) else {
                malformed = true; return
            }
            closed = true
        default:
            if control { malformed = true; return }
            if started && !closed {
                thought.append(id)
                if thought.count <= 12 {
                    let prefix = decode(thought)
                    if !header.hasPrefix(prefix) && !prefix.hasPrefix(header) { malformed = true }
                }
            } else {
                body.append(id)
            }
        }
    }

    func reasoning(decode: ([Int]) -> String) -> String {
        let value = decode(thought)
        return value.hasPrefix(header) ? String(value.dropFirst(header.count)) : ""
    }

    func finish(ended: Bool, maxTokens: Int, answer: String) -> TextFinishReason {
        if malformed { return .incomplete }
        if !ended && raw.count == maxTokens { return .length }
        return ended && (!started || closed) && !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .stop : .incomplete
    }
}

extension GemmaEngine {
    static func generate(_ container: ModelContainer, input: GemmaInputs, images: [URL],
                         emit: @escaping EngineEmitter) async throws -> InferenceResult {
        try await container.perform { (context: ModelContext) in
            defer {
                MLX.Stream.gpu.synchronize()
                MLX.Stream.cpu.synchronize()
            }
            try Task.checkCancellation()
            let tokenizer = context.tokenizer
            let eos = context.configuration.eosTokenIds
            guard eos == Set([1, 106, 50]), tokenizer.eosTokenId == 1,
                  context.configuration.extraEOSTokens.isEmpty, context.configuration.stopStrings?.isEmpty != false,
                  let open = tokenizer.convertTokenToId("<|channel>"),
                  let close = tokenizer.convertTokenToId("<channel|>"),
                  tokenizer.decode(tokenIds: [open]) == "<|channel>",
                  tokenizer.decode(tokenIds: [close]) == "<channel|>" else {
                throw InferenceFailure.invalidRequest("Unexpected conversation markers")
            }
            let messages = try input.messages()
            let source = UserInput(messages: messages, images: images.map { .url($0) },
                                   additionalContext: ["enable_thinking": input.thinking])
            let prepared = try await context.processor.prepare(input: source)
            let count = prepared.text.tokens.size
            guard count > 0, count <= input.inputLimit, count <= 262144 - input.outputLimit else {
                throw InferenceFailure.invalidRequest("Prompt exceeds context")
            }
            try Task.checkCancellation()
            let params = GenerateParameters(maxTokens: input.outputLimit, temperature: input.temperature,
                                            topP: input.topP, topK: input.topK, normalizedTopKFirst: input.topK > 0,
                                            prefillStepSize: 256, seed: input.seed)
            var iterator = try TokenIterator(input: prepared, model: context.model,
                cache: context.model.newCache(parameters: params), processor: params.processor(),
                sampler: TextSampler(base: params.sampler()), prefillStepSize: params.prefillStepSize, maxTokens: params.maxTokens)
            var channels = GemmaChannels(open: open, close: close)
            var rawStream = IncrementalTextDecoder(), thoughtStream = IncrementalTextDecoder(), bodyStream = IncrementalTextDecoder()
            var terminal: Int?
            var raw = "", thought = "", body = ""
            let decode: ([Int]) -> String = { tokenizer.decode(tokenIds: $0) }
            while true {
                try Task.checkCancellation()
                guard let id = iterator.next() else { break }
                try Task.checkCancellation()
                if eos.contains(id) || id == tokenizer.unknownTokenId {
                    terminal = id
                    break
                }
                let token = tokenizer.convertIdToToken(id) ?? ""
                let control = token.hasPrefix("<|") || token.hasSuffix("|>") || ["<pad>", "<mask>", "<bos>"].contains(token)
                channels.push(id, control: control, decode: decode)
                raw = decode(channels.raw)
                thought = channels.reasoning(decode: decode)
                body = decode(channels.body)
                let r = try rawStream.consume(raw) ?? ""
                let h = try thoughtStream.consume(thought) ?? ""
                let b = try bodyStream.consume(body) ?? ""
                if !r.isEmpty || !h.isEmpty || !b.isEmpty {
                    try await emit(.textPartial(raw: r, reasoning: h, text: b))
                }
                if channels.malformed { break }
            }
            try Task.checkCancellation()
            let r = try rawStream.consume(raw, final: true) ?? ""
            let h = try thoughtStream.consume(thought, final: true) ?? ""
            let b = try bodyStream.consume(body, final: true) ?? ""
            if !r.isEmpty || !h.isEmpty || !b.isEmpty {
                try await emit(.textPartial(raw: r, reasoning: h, text: b))
            }
            try Task.checkCancellation()
            let ended = terminal.map(eos.contains) ?? false
            let reason = channels.finish(ended: ended, maxTokens: input.outputLimit, answer: body)
            return InferenceResult(metadata: [
                "promptTokens": String(count), "generationTokens": String(channels.raw.count),
                "stopReason": reason.rawValue, "terminationToken": terminal.map { String($0) } ?? "none",
                "seed": String(input.seed), "imageCount": String(images.count)
            ], textResponse: TextResponse(rawText: raw, reasoningText: thought.isEmpty ? nil : thought,
                finalText: body.isEmpty ? nil : body, finishReason: reason,
                reasoningEnd: channels.started ? (channels.closed ? .model : .notEnded) : nil))
        }
    }
}
