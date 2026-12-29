import Foundation
import MLX
import MLXNN
import MLXVLM
import Testing

/// Only the tiny deterministic reference made by Reference/text.py is consumed.
/// Production uses the same Unified model and cache implementation.
struct GemmaNumericalTests {
    struct Tensor: Decodable {
        let shape: [Int]
        let values: [Float]
        var array: MLXArray { MLXArray(values, shape) }
    }
    struct Fixture: Decodable {
        let weights: [String: Tensor]
        let logits: Tensor
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_GEMMA_REFERENCE"] != nil))
    func incrementalTextMatchesFullReference() throws {
        try GemmaComponentTests.loadTestLibrary()
        let source = try #require(ProcessInfo.processInfo.environment["D_GEMMA_REFERENCE"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: source))
        let fixture = try JSONDecoder().decode(Fixture.self, from: bytes)
        let config = """
        {
          "model_type": "gemma4_unified", "image_token_id": 62, "audio_token_id": 63,
          "video_token_id": 60, "tie_word_embeddings": true,
          "text_config": {
            "model_type": "gemma4_unified_text", "hidden_size": 32, "intermediate_size": 64,
            "num_hidden_layers": 2, "num_attention_heads": 2, "num_key_value_heads": 1,
            "num_global_key_value_heads": 1, "head_dim": 16, "global_head_dim": 16,
            "vocab_size": 64, "vocab_size_per_layer_input": 64, "num_kv_shared_layers": 0,
            "hidden_size_per_layer_input": 0, "sliding_window": 8, "sliding_window_pattern": 2,
            "attention_k_eq_v": true, "use_double_wide_mlp": false, "rms_norm_eps": 1e-6,
            "layer_types": ["sliding_attention", "full_attention"], "tie_word_embeddings": true,
            "final_logit_softcapping": 30.0,
            "rope_parameters": {
              "full_attention": {"rope_type": "proportional", "rope_theta": 1000000.0, "partial_rotary_factor": 0.25},
              "sliding_attention": {"rope_type": "default", "rope_theta": 10000.0}
            }
          },
          "vision_config": null, "audio_config": null
        }
        """
        let model = try Gemma4Unified(JSONDecoder().decode(Gemma4UnifiedConfiguration.self, from: Data(config.utf8)))
        let flat = fixture.weights.mapValues(\.array)
        try model.update(parameters: ModuleParameters.unflattened(flat), verify: .all)
        let cache = model.newCache(parameters: nil)
        let expected = fixture.logits.array
        try #require(expected.shape == [10, 64])
        let first = model(MLXArray([Int32(2), 5, 11, 61, 0, 9], [1, 6]), cache: cache)
        eval(first)
        try #require(first.shape == [1, 6, 64])
        func compare(_ output: MLXArray, _ target: MLXArray, _ position: Int) {
            let delta = abs(output - target)
            print("TEXT_REFERENCE", position, delta.max().item(Float.self))
            #expect((delta .<= (1e-5 + 1e-5 * abs(target))).all().item(Bool.self))
        }
        compare(first[0], expected[0..<6], 6)
        for (offset, token) in [Int32(7), 3, 14, 22].enumerated() {
            let step = model(MLXArray([token], [1, 1]), cache: cache)
            eval(step)
            try #require(step.shape == [1, 1, 64])
            compare(step[0, 0], expected[6 + offset], 7 + offset)
        }
    }
}
