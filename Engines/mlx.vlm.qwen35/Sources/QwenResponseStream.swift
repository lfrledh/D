import DMLXBackend
import DInference
import Foundation

/// Separates Qwen's token channels while exposing only safe final-body prefixes.
/// Tool content stays buffered until QwenTextResponse validates each complete block.
struct QwenResponseStream {
    private let openID: Int
    private let closeID: Int
    private let tools: [TextToolDefinition]
    private var inReasoning: Bool
    private var endedReasoning: Bool
    private var malformedChannel = false
    private var budgetClosed = false
    private var repeatedCloseOffset: Int?
    private var sawClose = false
    private var sawOpen = false
    private var lateThought = false
    private var thoughtTokens = [Int]()
    private var finalTokens = [Int]()
    private var decoder = IncrementalTextDecoder()
    private var rawDecoder = IncrementalTextDecoder()
    private var reasoningDecoder = IncrementalTextDecoder()
    private var thoughtFilter = ThoughtFilter()

    /// Hold an ambiguous tail only. Keep raw untouched, never use it as preview.
    /// A control block embedded inside thought is not an answer/tool invocation.
    private struct ThoughtFilter {
        private static let blocks = [("<tool_call", "</tool_call>"), ("<function=", "</function>"),
                                     ("<parameter=", "</parameter>"), ("<think>", "</think>"), ("<|", "|>")]
        private var stack: [String] = []
        private var tail = ""
        private(set) var malformed = false
        var closing: String? { stack.last }
        var complete: Bool { !malformed && stack.isEmpty }

        mutating func take(_ delta: String, final: Bool = false) -> String {
            guard !malformed else { return "" }
            tail += delta
            var output = ""
            while !tail.isEmpty {
                // Match in stream order even inside a hidden payload. A close
                // for an outer block cannot end an unfinished parameter.
                guard let start = tail.firstIndex(where: { $0 == "<" || ($0 == "|" && closing == "|>") }) else {
                    if stack.isEmpty { output += tail }
                    tail = ""
                    break
                }
                if stack.isEmpty { output += tail[..<start] }
                tail.removeSubrange(..<start)
                if let end = closing, tail.hasPrefix(end) {
                    stack.removeLast()
                    tail.removeFirst(end.count)
                } else if let (opening, end) = Self.blocks.first(where: { tail.hasPrefix($0.0) }) {
                    guard !stack.contains(end) else { malformed = true; tail = ""; break }
                    stack.append(end)
                    tail.removeFirst(opening.count)
                } else if Self.blocks.contains(where: { $0.1 != "|>" && tail.hasPrefix($0.1) }) {
                    malformed = true; tail = ""; break
                } else if !final && Self.blocks.contains(where: { $0.0.hasPrefix(tail) || $0.1.hasPrefix(tail) }) {
                    break
                } else if ["<tool", "</tool", "<function", "</function", "<parameter", "</parameter"]
                    .contains(where: { tail.hasPrefix($0) }) || QwenTextResponse.startsThoughtMarker(tail[...]) {
                    // An ambiguous literal such as x<t is safe once complete.
                    // A malformed reserved marker must never release its payload.
                    malformed = true; tail = ""; break
                } else {
                    let next = tail.removeFirst()
                    if stack.isEmpty { output.append(next) }
                }
            }
            return output
        }
    }
    private var pending = ""
    private var blocked = false
    private var toolBlock: String?
    private var delivered = ""
    var reasoningTokenCount: Int { thoughtTokens.count }
    /// Includes tool markup; channel markers and EOS are counted separately.
    var bodyChannelTokenCount: Int { finalTokens.count }

    init(openID: Int, closeID: Int, thinking: Bool, tools: [TextToolDefinition]? = nil) {
        self.openID = openID
        self.closeID = closeID
        self.tools = tools ?? []
        inReasoning = thinking
        endedReasoning = !thinking
    }

    mutating func accept(_ token: Int, decode: ([Int]) -> String) throws -> String? {
        if token == openID {
            if sawOpen || sawClose || !finalTokens.isEmpty || toolBlock != nil || blocked {
                // A first, explicit thought after plain text is out of order.
                // Keep that delimited thought for inspection, never for adoption.
                // Never switch into a partial tool or an ambiguous second block.
                lateThought = !sawOpen && !sawClose && !malformedChannel && !finalTokens.isEmpty &&
                    toolBlock == nil && !blocked && pending.isEmpty && thoughtTokens.isEmpty
                inReasoning = lateThought
                malformedChannel = true
                repeatedCloseOffset = nil
                sawOpen = true
                return nil
            }
            sawOpen = true
            inReasoning = true
            endedReasoning = false
            return nil
        }
        if token == closeID {
            if inReasoning {
                // Recheck the whole channel before admitting the first body
                // delta. The preview decoder may still hold an ambiguous tail.
                var check = ThoughtFilter()
                _ = check.take(decode(thoughtTokens), final: true)
                if !check.complete { malformedChannel = true }
            }
            if !inReasoning {
                if !malformedChannel && budgetClosed && !sawOpen && !finalTokens.isEmpty {
                    repeatedCloseOffset = finalTokens.count
                } else {
                    repeatedCloseOffset = nil
                }
                malformedChannel = true
            }
            sawClose = true
            inReasoning = false
            endedReasoning = true
            return nil
        }
        if inReasoning {
            guard !malformedChannel || lateThought else { return nil }
            thoughtTokens.append(token)
            return nil
        }
        finalTokens.append(token)
        // Retain channel data for the final structured response, but never
        // publish additional body previews after a malformed channel sequence.
        guard !malformedChannel else { return nil }
        guard let delta = try decoder.consume(decode(finalTokens)) else { return nil }
        return scan(delta)
    }

    mutating func acceptPartial(_ token: Int, hiddenByBudget: Bool = false, raw: String,
                                decode: ([Int]) -> String) throws -> InferenceOutput? {
        // Consume the injected channel marker, but keep the explanatory text
        // and its surrounding newlines in raw alone.
        if hiddenByBudget && token == closeID && inReasoning && !sawClose { budgetClosed = true }
        let text = hiddenByBudget && token != closeID ? "" : try accept(token, decode: decode) ?? ""
        return try partial(raw: raw, text: text, final: false, decode: decode)
    }

    /// Flush tokenizer tails only after a genuine completed generation. A cancelled
    /// producer cannot emit after Runtime closes admission; accepted events drain.
    mutating func partial(raw: String, text: String, final: Bool,
                          decode: ([Int]) -> String) throws -> InferenceOutput? {
        let rawDelta = try rawDecoder.consume(raw, final: final) ?? ""
        let thoughtEnded = final || sawClose
        let reasoning = thoughtFilter.take(try reasoningDecoder.consume(decode(thoughtTokens), final: thoughtEnded) ?? "",
                                           final: thoughtEnded)
        guard !rawDelta.isEmpty || !reasoning.isEmpty || !text.isEmpty else { return nil }
        return .textPartial(raw: rawDelta, reasoning: reasoning, text: text)
    }

    mutating func finish(raw: String, stopped: String, tools: [TextToolDefinition]?, runID: UUID?,
                         decode: ([Int]) -> String) throws -> (response: TextResponse, delta: String?) {
        var final = inReasoning || malformedChannel || !endedReasoning ? nil : decode(finalTokens)
        // Only the exact budget-boundary echo has an unambiguous body. Compare
        // both complete payloads as bytes, including spaces. Do not trim user
        // content, parse markup twice, or select one of two different answers.
        if let offset = repeatedCloseOffset, !inReasoning, !sawOpen, stopped == "stop",
           self.tools.isEmpty, tools?.isEmpty != false, !blocked, toolBlock == nil {
            let first = decode(Array(finalTokens.prefix(offset)))
            let second = decode(Array(finalTokens.dropFirst(offset)))
            let line = String(first.dropLast())
            if first.last == "\n", !line.isEmpty, !line.contains(where: \.isNewline), !line.contains("<"),
               second.utf8.elementsEqual(("\n\n" + line).utf8),
               raw.utf8.suffix(("</think>\n\n" + first + "</think>" + second).utf8.count)
                   .elementsEqual(("</think>\n\n" + first + "</think>" + second).utf8) {
                final = first
            }
        }
        var completeFilter = ThoughtFilter()
        let visible = completeFilter.take(decode(thoughtTokens), final: true)
        let reasoning = visible.isEmpty ? nil : visible
        let response = QwenTextResponse.assemble(raw: raw, reasoning: reasoning, final: final,
                                                  stopped: stopped, tools: tools, runID: runID)
        guard let complete = response.finalText else { return (response, nil) }
        // The authoritative parser has now accepted the entire body. It can
        // release ordinary text held as a possible delimiter stem, including
        // text buffered by the incremental decoder, without exposing tool XML.
        let completeBytes = Array(complete.utf8)
        let deliveredBytes = Array(delivered.utf8)
        guard completeBytes.starts(with: deliveredBytes),
              let suffix = String(bytes: completeBytes.dropFirst(deliveredBytes.count), encoding: .utf8) else {
            throw InferenceFailure.backendFailed("Qwen final body disagrees with delivered text.")
        }
        delivered += suffix
        return (response, suffix.isEmpty ? nil : suffix)
    }

    private mutating func scan(_ delta: String) -> String? {
        guard !blocked else { return nil }
        pending += delta
        var safe = ""
        // A complete, validated tool block can be skipped and ordinary body text
        // after it can stream. An incomplete or invalid block stays private.
        let stems = ["<tool", "</tool", "<function", "</function", "<parameter", "</parameter",
                     "<think", "</think", "<|"]
        while !pending.isEmpty {
            if let block = toolBlock {
                let combined = block + pending
                guard let close = combined.range(of: "</tool_call>") else {
                    toolBlock = combined
                    pending = ""
                    break
                }
                let candidate = String(combined[..<close.upperBound])
                let parsed = QwenTextResponse.parseFinal(candidate, tools: tools)
                guard parsed.error == nil, parsed.calls.count == 1, parsed.text.isEmpty else {
                    blocked = true
                    pending = ""
                    break
                }
                toolBlock = nil
                pending = String(combined[close.upperBound...])
                continue
            }
            guard let angle = pending.firstIndex(of: "<") else {
                safe += pending
                pending = ""
                break
            }
            safe += pending[..<angle]
            pending = String(pending[angle...])
            if stems.contains(where: { pending.hasPrefix($0) }) {
                if pending.hasPrefix("<tool_call>") {
                    toolBlock = ""
                    continue
                }
                if "<tool_call>".hasPrefix(pending) { break }
                blocked = true
                pending = ""
                break
            }
            if stems.contains(where: { $0.hasPrefix(pending) }) { break }
            safe += "<"
            pending.removeFirst()
        }
        delivered += safe
        return safe.isEmpty ? nil : safe
    }
}
