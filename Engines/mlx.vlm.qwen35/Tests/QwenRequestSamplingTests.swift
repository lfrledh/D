@testable import DAdapterVisionTextEngine
import DInference
@testable import DMLXBackend
import MLX
import MLXLMCommon
import Testing

@Suite("Qwen request sampling")
struct QwenRequestSamplingTests {
    @Test(arguments: [TextLoadingStrategy.resident, .ssdLayered])
    func officialParametersAffectSampling(strategy: TextLoadingStrategy) throws {
        try Device.withDefaultDevice(.cpu) {
            func parameters(topK: Int, minP: Float) -> GenerateParameters {
                let request = TextRequest(prompt: "Test", maxTokens: 64, temperature: 1,
                    topP: 1, loadingStrategy: strategy, topK: topK, minP: minP,
                    presencePenalty: 1.5, repetitionPenalty: 1)
                return MLXQwenVLMBackend.samplingParameters(for: request, seed: 42)
            }
            let official = parameters(topK: 20, minP: 0)
            var processor = try #require(official.processor())
            processor.prompt(MLXArray([Int32(0)]))
            processor.didSample(token: MLXArray([Int32(2)]))
            for _ in 0..<21 { processor.didSample(token: MLXArray([Int32(1)])) }
            let penalties = processor.process(logits: MLXArray.zeros([1, 4])).asArray(Float.self)
            #expect(penalties == [0, -1.5, -1.5, 0])

            // Distinct logits avoid ambiguous ties at rank 20. Repeated rows
            // exercise the sampler without loading weights or using the GPU.
            let scores = MLXArray((0..<32).map { Float($0) / 32 }).reshaped([1, 32])
            let logits = broadcast(scores, to: [512, 32])
            let top20 = Set(official.sampler().sample(logits: logits).asArray(Int.self))
            #expect(top20 == Set(12..<32))
            let unfiltered = Set(parameters(topK: 0, minP: 0).sampler()
                .sample(logits: logits).asArray(Int.self))
            #expect(unfiltered == Set(0..<32))
            let highThreshold = Set(parameters(topK: 0, minP: 0.99).sampler()
                .sample(logits: logits).asArray(Int.self))
            #expect(highThreshold == [31])
        }
    }
}
