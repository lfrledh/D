import DInference
@testable import DMLXBackend
import Foundation
import MLXLMCommon
import Tokenizers
import Testing

@Suite("Text stream exact Unicode delivery")
struct IncrementalTextDecoderTests {
    @Test("Scalar extensions never disappear", arguments: [
        ["e", "e\u{0301}", "e\u{0301}!"],
        ["👩", "👩\u{200D}", "👩\u{200D}💻", "👩\u{200D}💻。"],
        ["👍", "👍🏽", "👍🏽好"],
        ["🇯", "🇯🇵", "🇯🇵!"],
        ["A", "A\r", "A\r\n", "A\r\n中", "A\r\n中文"]
    ])
    func scalarExtensions(prefixes: [String]) throws {
        var decoder = IncrementalTextDecoder()
        var joined = ""
        for prefix in prefixes { joined += try decoder.consume(prefix) ?? "" }
        joined += try decoder.consume(prefixes.last!, final: true) ?? ""
        #expect(Array(joined.utf8) == Array(prefixes.last!.utf8))
    }

    @Test("Incomplete UTF-8 is held until a complete decoding exists")
    func incompleteBytes() throws {
        var decoder = IncrementalTextDecoder()
        #expect(try decoder.consume("A") == "A")
        #expect(try decoder.consume("A\u{fffd}") == nil)
        #expect(try decoder.consume("A\u{fffd}\u{fffd}") == nil)
        #expect(try decoder.consume("A中") == "中")
        #expect(try decoder.consume("A中", final: true) == nil)
    }

    @Test("Final tokenizer replacement is delivered, not silently omitted")
    func finalReplacement() throws {
        var decoder = IncrementalTextDecoder()
        #expect(try decoder.consume("中") == "中")
        #expect(try decoder.consume("中\u{fffd}") == nil)
        #expect(try decoder.consume("中\u{fffd}", final: true) == "\u{fffd}")
        #expect(try decoder.consume("中\u{fffd}", final: true) == nil)
    }

    @Test("Decoded prefix rewrite fails, including canonical-equivalent normalization", arguments: [
        ["AB", "A"], ["AB", "AC"], ["é", "e\u{0301}"], ["e\u{0301}", "é"]
    ])
    func prefixRewrite(prefixes: [String]) throws {
        var decoder = IncrementalTextDecoder()
        _ = try decoder.consume(prefixes[0])
        #expect(throws: InferenceFailure.self) { try decoder.consume(prefixes[1], final: true) }
        // A rejected prefix never changes the previously delivered history.
        #expect(try decoder.consume(prefixes[0] + "!", final: true) == "!")
    }

    @Test("Empty and repeated output does not duplicate text")
    func emptyAndRepeated() throws {
        var decoder = IncrementalTextDecoder()
        #expect(try decoder.consume("") == nil)
        #expect(try decoder.consume("原文") == "原文")
        #expect(try decoder.consume("原文") == nil)
        #expect(try decoder.consume("原文", final: true) == nil)
    }

    @Test func installedTemplateRemovesOnlyOneSourceLineEnding() {
        for ending in ["\n", "\r", "\r\n"] {
            let source = "{{ 'answer\\n' }}\n"
            #expect(LocalTokenizer.installedSourceForRendering(source + ending) == source)
        }
        #expect(LocalTokenizer.installedSourceForRendering("{{ 'answer\\n' }}") == "{{ 'answer\\n' }}")
    }

    // Fixed test-mlx.sh 0.5B fixture, revision a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3.
    // Reference from the original embedded template with add_generation_prompt=true.
    @Test func singleUserPromptMatchesLocalReferenceTokens() async throws {
        let directory = try realModelDirectory()
        var files = [String: UInt64]()
        for name in ["tokenizer.json", "tokenizer_config.json"] {
            files[name] = UInt64(try Data(contentsOf: directory.appendingPathComponent(name)).count)
        }
        let selected = LocalModelFileSet(revision: "a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3", files: files)
        let tokenizer = try await LocalTokenizerLoader(fileSet: selected).loadLocal(from: directory)
        let input = UserInput(prompt: "12+13 等于几？只回答数字")
        let tokens = try tokenizer.applyChatTemplate(
            messages: DefaultMessageGenerator().generate(from: input), tools: input.tools,
            additionalContext: input.additionalContext)
        let expected = [
            151644, 8948, 198, 2610, 525, 1207, 16948, 11, 3465, 553,
            54364, 14817, 13, 1446, 525, 264, 10950, 17847, 13, 151645,
            198, 151644, 872, 198, 16, 17, 10, 16, 18, 10236,
            255, 231, 34204, 99195, 11319, 91680, 102104, 82587, 151645, 198,
            151644, 77091, 198
        ]
        #expect(tokens == expected)
        let preview = try tokenizer.preview(messages: DefaultMessageGenerator().generate(from: input),
                                            tools: input.tools, additionalContext: input.additionalContext)
        #expect(preview.0 == tokenizer.sourceTemplate)
        #expect(preview.1.hasSuffix("<|im_start|>assistant\n"))
        #expect(preview.2 == expected)
    }

    @Test("Fixed local tokenizer delivers the whole Unicode text without loading weights")
    func actualTokenizerRoundtrip() async throws {
        let directory = try realModelDirectory()
        let config = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            directory.appendingPathComponent("tokenizer.json"))) as? [String: Any])
        #expect((config["normalizer"] as? [String: Any])?["type"] as? String == "NFC")
        let tokenizer = try await AutoTokenizer.from(modelFolder: directory)
        // The fixed model declares NFC before encoding. Source/prompt storage and
        // our stream adapter must not normalize; these are different contracts.
        let examples = [
            ("Cafe\u{0301} 👩‍💻 👍🏽 🇯🇵", "Caf\u{00e9} 👩‍💻 👍🏽 🇯🇵"),
            ("第一行\r\n第二行\n第三行", "第一行\r\n第二行\n第三行"),
            ("甲 < 乙，原文保持", "甲 < 乙，原文保持"),
            ("replacement: \u{fffd}", "replacement: \u{fffd}")
        ]
        for (text, expected) in examples {
            let tokens = tokenizer.encode(text: text, addSpecialTokens: false)
            let full = tokenizer.decode(tokens: tokens)
            #expect(Array(full.utf8) == Array(expected.utf8))
            var decoder = IncrementalTextDecoder()
            var joined = ""
            for end in 1...tokens.count {
                joined += try decoder.consume(tokenizer.decode(tokens: Array(tokens.prefix(end)))) ?? ""
            }
            joined += try decoder.consume(full, final: true) ?? ""
            #expect(Array(joined.utf8) == Array(full.utf8))
        }
    }

    @Test("Local tokenizer fails closed for missing or damaged selected templates", arguments: ["missing", "jinja", "json"])
    func localTemplateIntegrity(kind: String) async throws {
        let source = try realModelDirectory()
        let root = try #require(ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"])
        let copy = URL(fileURLWithPath: root).appendingPathComponent("tokenizer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
        for name in ["config.json", "tokenizer.json", "tokenizer_config.json"] {
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        if kind == "missing" {
            let url = copy.appendingPathComponent("tokenizer_config.json")
            var config = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            config.removeValue(forKey: "chat_template")
            try JSONSerialization.data(withJSONObject: config).write(to: url)
        } else {
            try Data([0xff, 0xfe]).write(to: copy.appendingPathComponent("chat_template." + kind))
        }
        await #expect(throws: (any Error).self) { _ = try await LocalTokenizerLoader().load(from: copy) }
        // Preserve this task's inputs for failure diagnosis; never edit the installed tokenizer.
    }

    @Test("Decoder retains ordinary text through the same SDK tool processor")
    func ordinaryToolPipeline() throws {
        let parts = ["甲 ", "<", " 乙 e", "\u{0301}", " 👩", "\u{200d}", "💻", "。"]
        var decoder = IncrementalTextDecoder()
        let processor = ToolCallProcessor(format: .json)
        var prefix = "", output = ""
        for part in parts {
            prefix += part
            if let delta = try decoder.consume(prefix) { output += processor.processChunk(delta) ?? "" }
        }
        if let delta = try decoder.consume(prefix, final: true) { output += processor.processChunk(delta) ?? "" }
        #expect(Array(output.utf8) == Array(prefix.utf8))
        #expect(processor.toolCalls.isEmpty)
    }

    @Test("A split complete tool call remains detectable; no tool is invoked")
    func splitToolCall() throws {
        let parts = ["<tool", "_call>", #"{"name":"fixture","arguments":{}}"#, "</tool", "_call>"]
        var decoder = IncrementalTextDecoder()
        let processor = ToolCallProcessor(format: .json)
        var prefix = "", output = ""
        for part in parts {
            prefix += part
            if let delta = try decoder.consume(prefix) { output += processor.processChunk(delta) ?? "" }
        }
        #expect(processor.toolCalls.count == 1)
        #expect(processor.toolCalls.first?.function.name == "fixture")
        #expect(output.isEmpty)
    }

    @Test("EOS returns incomplete tool markup as ordinary text without dropping the tail")
    func incompleteToolTailFlush() throws {
        var decoder = IncrementalTextDecoder()
        let processor = ToolCallProcessor(format: .json)
        let pending = try decoder.consume("<tool")
        let delta = try #require(pending)
        #expect(processor.processChunk(delta) == nil)
        #expect(try decoder.consume("<tool", final: true) == nil)
        #expect(processor.toolCalls.isEmpty)
        #expect(processor.processEOS(returnBufferedText: true) == "<tool")
        #expect(processor.toolCalls.isEmpty)
        #expect(processor.processEOS(returnBufferedText: true) == nil)
    }

}
