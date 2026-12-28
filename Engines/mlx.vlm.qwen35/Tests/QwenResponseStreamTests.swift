@testable import DAdapterVisionTextEngine
import DInference
import Foundation
import Testing
@testable import DMLXBackend

@Suite("Qwen incremental final-body stream")
struct QwenResponseStreamTests {
    private let open = 10_001
    private let close = 10_002

    private var tool: TextToolDefinition {
        TextToolDefinition(name: "sum", description: "Sum", parameters: [
            "type": .string("object"),
            "properties": .object([
                "value": .object(["type": .string("integer")]),
                "payload": .object(["type": .string("object"), "properties": .object([
                    "items": .object(["type": .string("array"), "items": .object(["type": .string("integer")])])
                ])])
            ]),
            "required": .array([.string("value")]),
            "additionalProperties": .bool(false)
        ])
    }

    private struct Feed {
        var stream: QwenResponseStream
        var pieces = [Int: String]()
        var tokens = [Int]()
        var output = ""
        var deltas = [String]()
        var events = [InferenceOutput]()
        var next = 1

        init(thinking: Bool, tools: [TextToolDefinition]? = nil) {
            stream = QwenResponseStream(openID: 10_001, closeID: 10_002,
                                        thinking: thinking, tools: tools)
            pieces[10_001] = "<think>"
            pieces[10_002] = "</think>"
        }

        mutating func text(_ value: String) throws {
            let id = next
            next += 1
            pieces[id] = value
            try token(id)
        }

        mutating func scalarTokens(_ value: String) throws {
            for scalar in value.unicodeScalars { try text(String(scalar)) }
        }

        mutating func token(_ id: Int, injected: Bool = false) throws {
            tokens.append(id)
            let table = pieces
            if let event = try stream.acceptPartial(id, hiddenByBudget: injected, raw: tokens.map { table[$0]! }.joined(),
                                                      decode: { ids in ids.map { table[$0]! }.joined() }) {
                events.append(event)
                if let delta = event.safeTextDelta, !delta.isEmpty { output += delta; deltas.append(delta) }
            }
        }

        mutating func finish(tools: [TextToolDefinition]? = nil) throws -> TextResponse {
            let raw = tokens.map { pieces[$0]! }.joined()
            let table = pieces
            let result = try stream.finish(raw: raw, stopped: "stop", tools: tools, runID: nil,
                                           decode: { ids in ids.map { table[$0]! }.joined() })
            if let event = try stream.partial(raw: raw, text: result.delta ?? "", final: true,
                                               decode: { ids in ids.map { table[$0]! }.joined() }) {
                events.append(event)
                if let delta = event.safeTextDelta, !delta.isEmpty { output += delta; deltas.append(delta) }
            }
            return result.response
        }
    }

    @Test func onlyAnExactBudgetEchoCanCollapseToASingleBody() throws {
        for (injected, copy, good) in [(true, "oak75", true), (false, "oak75", false),
            (true, "oak75 ", false), (true, "Oak75", false), (true, "oak75\n", false)] {
            var feed = Feed(thinking: true)
            try feed.text("reason")
            try feed.token(close, injected: injected)
            feed.pieces[9_001] = "\n\n"
            try feed.token(9_001, injected: injected)
            try feed.scalarTokens("oak75\n")
            try feed.token(close)
            try feed.text("\n")
            try feed.text("\n" + copy)
            let response = try feed.finish()
            #expect(response.finishReason == (good ? .stop : .incomplete))
            #expect(response.finalText == (good ? "oak75\n" : nil))
            #expect(response.rawText == "reason</think>\n\noak75\n</think>\n\n" + copy)
            if good { #expect(feed.output == response.finalText) }
        }
    }

    @Test func thoughtResumesOnlyAfterAnUnambiguousClosedControlBlock() throws {
        var f = Feed(thinking: true)
        try f.scalarTokens("before<tool_call>arg</tool_call>after<")
        try f.token(close)
        try f.text("ok")
        let response = try f.finish()
        #expect(response.reasoningText == "beforeafter<")
        let preview = f.events.compactMap { item -> String? in
            if case .textPartial(_, let thought, _) = item { return thought }
            return nil
        }.joined()
        #expect(preview == response.reasoningText)
        var bad = Feed(thinking: false, tools: [tool])
        try bad.text("<tool_call><function=sum><parameter=value>")
        try bad.token(open)
        try bad.scalarTokens("argument")
        try bad.token(close)
        try bad.text("</parameter></function></tool_call>")
        let rejected = try bad.finish(tools: [tool])
        #expect(rejected.finishReason == .incomplete && rejected.reasoningText == nil && bad.output.isEmpty)
        let malformed = "<parameter=value>arg</parameter><tool_call><function=sum><parameter=value>1</parameter></function></tool_call>"
        #expect(QwenTextResponse.parseFinal(malformed, tools: [tool]).error != nil)
    }

    @Test func splitControlBlocksNeverEnterThoughtPreviewOrFinalThought() throws {
        for block in ["<tool_call>secret</tool_call>", "<|im_end|>", "<think>hidden", "<function=test>"] {
            var feed = Feed(thinking: true)
            try feed.scalarTokens("x < 4" + block)
            try feed.token(close)
            try feed.text("ok")
            let response = try feed.finish()
            let shown = feed.events.compactMap { event -> String? in
                if case .textPartial(_, let value, _) = event { return value }
                return nil
            }.joined()
            #expect(shown == "x < 4")
            #expect(response.reasoningText == shown)
            #expect(response.rawText.contains(block))
            if block.hasSuffix("</tool_call>") || block.hasSuffix("|>") {
                #expect(response.finalText == "ok")
            } else {
                #expect(response.finishReason == .incomplete && response.finalText == nil && feed.output.isEmpty)
            }
        }
    }

    @Test func crossedThoughtDelimitersCannotPublishPayloadAsText() throws {
        for block in ["</parameter", "<parameter x>secret</parameter>",
                      "<think x>secret</think x>", "<parameter=x>", "<tool_call><parameter=x></tool_call>hidden</parameter>"] {
            var feed = Feed(thinking: true)
            try feed.scalarTokens("safe" + block)
            try feed.token(close)
            try feed.text("payload")
            let result = try feed.finish()
            #expect(result.finishReason == .incomplete && result.finalText == nil)
            #expect(result.rawText.hasSuffix("payload") && result.reasoningText == "safe" && feed.output.isEmpty)
            let preview = feed.events.compactMap { item -> String? in
                if case .textPartial(_, let thought, _) = item { return thought }
                return nil
            }.joined()
            #expect(preview == "safe")
        }
        for malformed in ["<think x>secret</think x>", "</think", "<think/>"] {
            var feed = Feed(thinking: false)
            try feed.scalarTokens("ok" + malformed)
            let result = try feed.finish()
            #expect(feed.output == "ok" && result.finishReason == .incomplete && result.finalText == nil)
        }
        var normal = Feed(thinking: true)
        try normal.scalarTokens("a<tool_call><parameter=x>hide</parameter></tool_call>x<t")
        try normal.token(close)
        try normal.text("ok")
        let result = try normal.finish()
        #expect(result.reasoningText == "ax<t" && result.finalText == "ok")
    }

    @Test func earlyDeltaAndThinkingModes() throws {
        var enabled = Feed(thinking: true)
        try enabled.text("private thought")
        #expect(enabled.output.isEmpty)
        try enabled.token(close)
        try enabled.text("early 中文")
        #expect(enabled.output == "early 中文") // Before completion exists.
        try enabled.text(" done")
        let response = try enabled.finish()
        #expect(response.reasoningText == "private thought")
        #expect(response.finalText == enabled.output)
        #expect(response.rawText == "private thought</think>early 中文 done")

        var disabled = Feed(thinking: false)
        try disabled.text("immediate")
        #expect(disabled.output == "immediate")
        #expect(try disabled.finish().finalText == "immediate")
    }

    @Test func ambiguousBoundariesAndEmptyAnswersNeverFinishSuccessfully() throws {
        var reentry = Feed(thinking: true)
        try reentry.text("analysis")
        try reentry.token(close)
        try reentry.token(open)
        try reentry.text("other")
        try reentry.token(close)
        try reentry.text("result")
        #expect(try reentry.finish().finishReason == .incomplete)
        #expect(reentry.output.isEmpty)
        var empty = Feed(thinking: true)
        try empty.token(close)
        try empty.text("  ")
        #expect(try empty.finish().finishReason == .incomplete)
        for stop in ["unknown", "error"] {
            let r = QwenTextResponse.assemble(raw: "uncertain", reasoning: nil, final: "uncertain",
                                              stopped: stop, tools: nil)
            #expect(r.finishReason == .incomplete && r.finalText == nil)
        }
    }
    @Test func channelMisuseStaysIncomplete() throws {
        var late = Feed(thinking: false)
        try late.text("preview")
        try late.token(open)
        try late.text("secret")
        try late.token(close)
        let lateResponse = try late.finish()
        #expect(lateResponse.finishReason == .incomplete)
        #expect(lateResponse.reasoningText == "secret")
        #expect(lateResponse.rawText == "preview<think>secret</think>")
        #expect(late.output == "preview")

        var duplicate = Feed(thinking: true)
        try duplicate.token(close)
        try duplicate.token(close)
        try duplicate.text("body")
        #expect(try duplicate.finish().finishReason == .incomplete)

        var unclosed = Feed(thinking: true)
        try unclosed.text("thought")
        #expect(try unclosed.finish().finishReason == .incomplete)
        #expect(unclosed.output.isEmpty)
    }

    @Test func invalidCloseStopsLaterTransientBodyAndRetainsRaw() throws {
        var feed = Feed(thinking: false)
        try feed.text("before")
        try feed.token(close)
        try feed.text("after")
        #expect(feed.output == "before")
        let response = try feed.finish()
        #expect(feed.output == "before")
        #expect(response.finalText == nil)
        #expect(response.finishReason == .incomplete)
        #expect(response.rawText == "before</think>after")

        var initialClose = Feed(thinking: false)
        try initialClose.token(close)
        try initialClose.text("private after invalid channel")
        let initialResponse = try initialClose.finish()
        #expect(initialClose.output.isEmpty)
        #expect(initialResponse.rawText == "</think>private after invalid channel")
        #expect(initialResponse.finishReason == .incomplete)
    }

    @Test func everyDelimiterSplitHoldsMarkup() throws {
        let markers = ["<tool_call>", "</tool_call>", "<function=sum>", "</function>",
                       "<parameter=value>", "</parameter>", "<think>", "</think>"]
        for marker in markers {
            for split in 1..<marker.count {
                var feed = Feed(thinking: false)
                try feed.text("before ")
                try feed.text(String(marker.prefix(split)))
                #expect(feed.output == "before ")
                try feed.text(String(marker.dropFirst(split)))
                try feed.text("private arguments")
                #expect(feed.output == "before ")
                let response = try feed.finish()
                #expect(response.finishReason == .incomplete)
                #expect(feed.output == "before ")
            }
        }
    }

    @Test func validCallsKeepArgumentsPrivateAndFinalTextExact() throws {
        let call = "<tool_call><function=sum><parameter=value>2</parameter>" +
            "<parameter=payload>{\"items\":[1,2,{\"deep\":[3]}]}</parameter></function></tool_call>"
        // The nested object does not match the declared array item schema.
        var malformed = Feed(thinking: false, tools: [tool])
        try malformed.text("first ")
        try malformed.scalarTokens(call)
        try malformed.text(" later")
        #expect(malformed.output == "first ")
        #expect(try malformed.finish(tools: [tool]).finishReason == .incomplete)

        let valid = "<tool_call><function=sum><parameter=value>2</parameter>" +
            "<parameter=payload>{\"items\":[1,2,3]}</parameter></function></tool_call>"
        var feed = Feed(thinking: false, tools: [tool])
        try feed.text("first ")
        #expect(feed.output == "first ")
        try feed.scalarTokens(valid)
        #expect(feed.output == "first ")
        try feed.text(" between ")
        #expect(feed.output == "first  between ") // The producer is still active.
        try feed.scalarTokens(valid)
        try feed.text(" tail")
        #expect(feed.output == "first  between  tail") // Before producer completion.
        let response = try feed.finish(tools: [tool])
        #expect(response.finishReason == .toolCalls)
        #expect(response.toolCalls.count == 2)
        #expect(response.finalText == "first  between  tail")
        #expect(feed.output == response.finalText)
        #expect(feed.deltas.joined() == response.finalText)
        #expect(feed.deltas.filter { $0.contains("<") }.isEmpty)
    }

    @Test func trailingMalformedToolCannotBecomeFinalText() throws {
        var feed = Feed(thinking: false)
        try feed.text("transient body ")
        try feed.scalarTokens("<tool_call><function=sum><parameter=value>2")
        #expect(feed.output == "transient body ")
        let response = try feed.finish(tools: [tool])
        #expect(response.finalText == nil)
        #expect(response.finishReason == .incomplete)
        #expect(response.rawText.hasSuffix("<parameter=value>2"))
    }

    @Test func successfulFinishReleasesOrdinaryDelimiterStemsExactlyOnce() throws {
        for body in ["2 <", "2 <t", "<thinking>"] {
            var feed = Feed(thinking: false)
            try feed.scalarTokens(body)
            let response = try feed.finish()
            #expect(response.finalText == body)
            #expect(feed.output == body)
            #expect(feed.deltas.joined() == body)
            #expect(try feed.finish().finalText == body)
            #expect(feed.output == body)
        }
    }

    @Test func completeToolThenUnicodeAndOrdinaryStemHasNoDuplicate() throws {
        let call = "<tool_call><function=sum><parameter=value>2</parameter></function></tool_call>"
        let suffix = " 中文 👩\u{200D}💻 <thinking>"
        var feed = Feed(thinking: false, tools: [tool])
        try feed.scalarTokens(call)
        try feed.scalarTokens(suffix)
        let response = try feed.finish(tools: [tool])
        #expect(response.finishReason == .toolCalls)
        #expect(response.toolCalls.count == 1)
        #expect(response.finalText == suffix)
        #expect(feed.output == suffix)
        #expect(feed.deltas.joined() == suffix)
        #expect(!feed.output.contains("<tool_call>"))
    }

    @Test func unicodeAndReplacementRemainByteExact() throws {
        let text = "中文 e\u{0301} 👩\u{200D}💻 \u{fffd}"
        var feed = Feed(thinking: false)
        try feed.scalarTokens(text)
        let response = try feed.finish()
        #expect(Array(feed.output.utf8) == Array(text.utf8))
        #expect(response.finalText == text)
    }
    @Test func acceptedThoughtAndRawAreAvailableBeforeCompletion() throws {
        var feed = Feed(thinking: true)
        try feed.text("中e\u{301}👩🏽‍💻")
        #expect(feed.output.isEmpty)
        #expect(feed.events == [.textPartial(raw: "中e\u{301}👩🏽‍💻", reasoning: "中e\u{301}👩🏽‍💻", text: "")])
        try feed.token(close)
        try feed.text("safe body ")
        try feed.text("<tool_call><function=sum>")
        #expect(feed.output == "safe body ")
        let raw = feed.events.compactMap { event -> String? in
            if case .textPartial(let value, _, _) = event { return value }; return nil
        }.joined()
        #expect(raw == "中e\u{301}👩🏽‍💻</think>safe body <tool_call><function=sum>")
        // No finish is called: cancellation must retain only accepted prefixes.
    }

    @Test func partialChannelsDelayBrokenUTF8ButFlushActualReplacementAtNormalEnd() throws {
        var stream = QwenResponseStream(openID: open, closeID: close, thinking: true)
        let decode: ([Int]) -> String = { ids in
            switch ids.count { case 0: ""; case 1: "\u{fffd}"; case 2: "中"; default: "中\u{fffd}" }
        }
        #expect(try stream.acceptPartial(1, raw: decode([1]), decode: decode) == nil)
        #expect(try stream.acceptPartial(2, raw: decode([1, 2]), decode: decode)
                == .textPartial(raw: "中", reasoning: "中", text: ""))
        #expect(try stream.acceptPartial(3, raw: decode([1, 2, 3]), decode: decode) == nil)
        #expect(try stream.partial(raw: decode([1, 2, 3]), text: "", final: true, decode: decode)
                == .textPartial(raw: "\u{fffd}", reasoning: "\u{fffd}", text: ""))
    }

}
