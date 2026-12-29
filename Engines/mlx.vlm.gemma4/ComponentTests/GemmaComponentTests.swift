import CryptoKit
#if DEBUG
@testable import DInference
#else
import DInference
#endif
import DMLXBackend
import Foundation
import MLX
import Testing
@testable import DAdapterGemma

private final class GemmaBundle: NSObject {}

@Suite(.serialized)
struct GemmaComponentTests {
    static func loadTestLibrary() throws {
        let bundle = Bundle(for: GemmaBundle.self)
        let library = try #require(bundle.resourceURL?.appendingPathComponent(
            "mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"))
        try #require(FileManager.default.isReadableFile(atPath: library.path))
        try bundle.loadAndReturnError()
    }

    @Test func splitChannelsAndBudget() {
        let parts = ["<|channel>", "<channel|>", "thou", "ght\n", "evidence", "answer"]
        func decode(_ ids: [Int]) -> String { ids.map { parts[$0] }.joined() }
        var x = GemmaChannels(open: 0, close: 1)
        for id in [0, 2, 3, 4] { x.push(id, decode: decode) }
        #expect(x.reasoning(decode: decode) == "evidence")
        #expect(x.body.isEmpty)
        #expect(x.finish(ended: false, maxTokens: 4, answer: "") == .length)
        #expect(x.finish(ended: true, maxTokens: 40, answer: "") == .incomplete)
        for id in [1, 5] { x.push(id, decode: decode) }
        #expect(decode(x.body) == "answer")
        #expect(decode(x.raw) == parts[0] + "thought\nevidence" + parts[1] + "answer")
        #expect(x.finish(ended: true, maxTokens: 8, answer: "answer") == .stop)
        #expect(x.finish(ended: false, maxTokens: 6, answer: "answer") == .length)
        x.push(0, decode: decode)
        var media = GemmaChannels(open: 0, close: 1)
        media.push(5, control: true, decode: decode)
        #expect(media.malformed && media.body.isEmpty)
        #expect(x.malformed)
        #expect(x.finish(ended: true, maxTokens: 8, answer: "answer") == .incomplete)
    }

    private func trialSpec() throws -> EngineDeclaration {
        let source = try SignedEngineIndex.catalog.get()
        #if DEBUG
        let spec = try #require(source.forExtensionTrial.models.first {
            $0.engine.id == GemmaEngine.engineID && $0.offered
        })
        #else
        let spec = try #require(source.models.first { $0.engine.id == GemmaEngine.engineID })
        #endif
        #expect(spec.extensionTrial == true)
        #expect(!source.projection(includingDevelopment: false).models.contains { $0.id == spec.id })
        return spec
    }

    @Test func declaredOrderAndImages() throws {
        let spec = try trialSpec()
        let root = FileManager.default.temporaryDirectory
        let image = TextImageReference(url: root.appendingPathComponent("test.png"), width: 12, height: 9,
                                       byteCount: 96, contentSHA256: String(repeating: "a", count: 64))
        let message = TextMessage(role: .user, parts: [.text("Before."), .image(image), .text("After.")])
        let fields: [String: EngineScalar] = ["seed": .number(42), "thinking": .flag(true)]
        let values: [String: [EngineInputValue]] = ["messages": [.message(message)]]
        let input = try GemmaInputs(spec.invocation(for: .text, inputs: values, parameters: fields,
                                                   method: nil, outputDirectory: root))
        #expect(input.conversation == [message])
        #expect(input.images == [image])
        #expect(input.thinking && input.topK == 64 && input.seed == 42)
        #expect(input.peak <= 12 << 30)
        func frozen(_ key: String, _ n: Decimal) throws -> EngineInvocation {
            var parameters = fields
            parameters[key] = .number(n)
            return try spec.invocation(for: .text, inputs: values, parameters: parameters, outputDirectory: root)
        }
        #expect(try GemmaInputs(frozen("topP", 1)).topP == 1)
        let tiny = try #require(Decimal(string: "1e-60"))
        for invalid in [Decimal.zero, tiny] {
            #expect(throws: InferenceFailure.self) { try frozen("topP", invalid) }
        }
        #expect(try GemmaInputs(frozen("maximumOutput", 262143)).outputLimit == 262143)
        #expect(throws: InferenceFailure.self) { try frozen("maximumOutput", 262144) }
        #expect(throws: (any Error).self) {
            _ = try spec.invocation(for: .text, inputs: values, parameters: fields,
                                    method: .layered, outputDirectory: root)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_GEMMA_WEIGHTS"] != nil))
    func realGeneration() async throws {
        try Self.loadTestLibrary()
        let env = ProcessInfo.processInfo.environment
        let source = URL(fileURLWithPath: try #require(env["D_TEST_GEMMA_WEIGHTS"]), isDirectory: true)
        let dest = URL(fileURLWithPath: try #require(env["D_TEST_GEMMA_OUTPUT"]), isDirectory: true)
        let spec = try trialSpec()
        let model = ModelReference(directory: source, revision: spec.executionRevision, installationID: UUID())
        let engine = GemmaEngine(root: dest)
        var values: [String: [EngineInputValue]] = ["prompt": [.text(try #require(env["D_TEST_GEMMA_PROMPT"]))]]
        if let path = env["D_TEST_GEMMA_IMAGE"] {
            let url = URL(fileURLWithPath: path)
            let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            values["images"] = [.file(url: url, sha256: digest)]
        }
        let limit = try #require(Int(env["D_TEST_GEMMA_MAX_OUTPUT"] ?? "512"))
        let fields: [String: EngineScalar] = ["seed": .number(42), "thinking": .flag(env["D_TEST_GEMMA_THINK"] == "1"),
            "maximumOutput": .number(Decimal(limit)), "maximumPromptTokens": .number(2048)]
        let frozen = try spec.invocation(for: .text, inputs: values, parameters: fields, method: nil, outputDirectory: dest)
        let req = try InferenceRequest.freeze(id: UUID(), model: model, input: .declared(frozen), memoryBudgetBytes: 12 << 30)
        let seal = try await engine.inspect(model, residency: .full, declaration: spec)
        let job = try EngineJob(request: req, declaration: spec, seal: seal.seal)
        let start = ContinuousClock.now
        let result: InferenceResult
        do {
            result = try await engine.run(job, declaration: spec) { _ in }
            print("generation", start.duration(to: .now), "peak", Memory.peakMemory)
            await engine.release()
        } catch {
            await engine.release()
            throw error
        }
        let response = try #require(result.textResponse)
        try JSONEncoder().encode(result).write(to: dest.appendingPathComponent("result.json"), options: .withoutOverwriting)
        #expect(response.finishReason == .stop)
        #expect(response.finalText?.isEmpty == false)
    }
}
