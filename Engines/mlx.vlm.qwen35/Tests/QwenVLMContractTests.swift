@testable import DAdapterVisionTextEngine
import CoreImage
import CoreMedia
import CryptoKit
import DInference
import Foundation
import MLX
@testable import MLXLMCommon
import MLXVLM
import Testing
@testable import DMLXBackend

@Suite("Qwen3.5 VLM metadata contract")
struct QwenVLMContractTests {
    @Test func contentionReportsCurrentOwnerAndWaitsForRealRelease() async throws {
        let gate = MLXExecutionLease()
        for preparing in [true, false] {
            let first = UUID(), second = UUID()
            try await gate.acquire(first, preparingModel: preparing)
            await gate.relinquish(second)
            do {
                try await gate.acquire(second, preparingModel: !preparing)
                Issue.record("Acquired an occupied execution lease")
            } catch let failure as InferenceFailure {
                #expect(failure == .executionBusy(preparingModel: preparing))
            }
            await gate.relinquish(first)
            try await gate.acquire(second)
            await gate.relinquish(second)
        }
    }

    @Test func generatedPresenceExcludesPromptRetainsDistantTokensAndCountsOnce() {
        var processor = PresencePenaltyContext(presencePenalty: 1.5,
            presenceContextSize: 64, includesPrompt: false)
        processor.prompt(MLXArray([1, 1]))
        let logits = MLXArray.zeros([1, 4], type: Float.self)
        #expect(processor.process(logits: logits)[0].asArray(Float.self) == [0, 0, 0, 0])
        processor.didSample(token: MLXArray(2))
        for _ in 0..<30 { processor.didSample(token: MLXArray(3)) }
        #expect(processor.process(logits: logits)[0].asArray(Float.self) == [0, 0, -1.5, -1.5])
        var fresh = PresencePenaltyContext(presencePenalty: 1.5,
            presenceContextSize: 64, includesPrompt: false)
        fresh.prompt(MLXArray([2, 3]))
        #expect(fresh.process(logits: logits)[0].asArray(Float.self) == [0, 0, 0, 0])
        var legacy = PresencePenaltyContext(presencePenalty: 1.5, presenceContextSize: 20)
        legacy.prompt(MLXArray([1]))
        #expect(legacy.process(logits: logits)[0].asArray(Float.self) == [0, -1.5, 0, 0])
        #expect(GenerateParameters(repetitionPenalty: 1, presencePenalty: 0).processor() == nil)
    }

    @Test func explicitTopKNormalizesBeforeNucleusFiltering() {
        let logits = log(MLXArray([0.5 as Float, 0.3, 0.2])[.newAxis, .ellipsis])
        let canonical = TopPSampler(temperature: 1, topP: 0.6, topK: 2, seed: 42, normalizedTopKFirst: true)
        let legacy = TopPSampler(temperature: 1, topP: 0.6, topK: 2, seed: 42)
        var oldTokens = Set<Int>()
        for _ in 0..<64 {
            #expect(canonical.sample(logits: logits).item(Int.self) == 0)
            oldTokens.insert(legacy.sample(logits: logits).item(Int.self))
        }
        #expect(oldTokens == [0, 1])
    }

    @Test func producerTimingCountsIntervalsAndExcludesTerminationToken() {
        var timing = GenerateTokenTiming()
        for i in 0..<512 { timing.recordToken(at: 100 + Double(i) * 0.05) }
        #expect(abs((timing.tokensPerSecond(in: 0..<512) ?? 0) - 20) < 1e-10)
        #expect(timing.tokensPerSecond(in: 0..<1) == nil)
        #expect(timing.tokensPerSecond(in: 0..<513) == nil)
        timing.recordTermination(99, kind: "eos")
        #expect(timing.tokenUptimes.count == 512 && timing.terminationToken == 99)
    }

    @Test func explicitTopKRetainsThresholdTies() {
        let sampler = TopPSampler(temperature: 1, topP: 0.95, topK: 1,
                                  seed: 42, normalizedTopKFirst: true)
        let logits = MLXArray([1 as Float, 1, 0])[.newAxis, .ellipsis]
        var tokens = Set<Int>()
        for _ in 0..<64 { tokens.insert(sampler.sample(logits: logits).item(Int.self)) }
        #expect(tokens == [0, 1])
        let tinyP = TopPSampler(temperature: 1, topP: 1e-10, topK: 2,
                                seed: 42, normalizedTopKFirst: true)
        #expect(tinyP.sample(logits: MLXArray([0 as Float, 2, 1])[.newAxis, .ellipsis]).item(Int.self) == 1)
    }

    @Test func executionSealRejectsSymbolicAncestorsAndSameSizeReplacement() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("weights"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("weights/model.safetensors")
        try Data("test weights".utf8).write(to: file)
        let model = ModelReference(directory: root, revision: "fixture"), backend = BackendDescriptor(id: "fixture", version: "1", capabilities: [.textGeneration])
        let before = try ModelExecutionSeal.capture(model, backend: backend, names: ["weights/model.safetensors"])
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("old"))
        try Data("test weights".utf8).write(to: file)
        #expect(try ModelExecutionSeal.capture(model, backend: backend, names: ["weights/model.safetensors"]).token != before.token)
        try FileManager.default.moveItem(at: root.appendingPathComponent("weights"), to: root.appendingPathComponent("held"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("weights"), withDestinationURL: root.appendingPathComponent("held"))
        #expect(throws: (any Error).self) { _ = try ModelExecutionSeal.capture(model, backend: backend, names: ["weights/model.safetensors"]) }
    }

    @Test func hybridStateBudgetUsesCapacityAndKeepsResidentProjection() throws {
        for (size, layers, full) in [("9B", 32, 8), ("27B", 64, 16)] {
            var config: [String: Any] = ["num_hidden_layers": layers, "full_attention_interval": 4, "vocab_size": 248320]
            config["layer_types"] = (0..<layers).map { ($0 + 1) % 4 == 0 ? "full_attention" : "linear_attention" }
            let make: (UInt64, UInt64) throws -> QwenLayeredResourceEstimate.StateBudget = { tokens, rows in
                try QwenLayeredResourceEstimate.stateBudget(text: config, size: size, tokens: tokens, projectionRows: rows, cacheLimit: 64 * 1024 * 1024)
            }
            for (tokens, capacity): (UInt64, UInt64) in [(255,256),(256,256),(257,512)] {
                let value = try make(tokens, 512)
                #expect(value.fullAttentionLayers == full && value.kvCapacity == capacity)
                #expect(value.kvGrowthPeak == UInt64(full) * 2 * 4 * 256 * capacity * 4 * 2)
                #expect(value.recurrent > 0 && value.convolution > 0 && value.stateReplacementReserve == value.recurrent + value.convolution)
            }
            let resident = try make(2304, 2048), layered = try make(2304, 512)
            #expect(resident.projection == layered.projection * 4)
            #expect(resident.kvGrowthPeak == layered.kvGrowthPeak)
            #expect(try make(.max, 512).total == .max)
            config["layer_types"] = Array(repeating: "full_attention", count: layers)
            #expect(throws: (any Error).self) { try QwenLayeredResourceEstimate.stateBudget(text: config, size: size, tokens: 2304, projectionRows: 512, cacheLimit: 0) }
        }
    }
    @Test func loadingStrategyIsExplicitAndLegacyJSONRemainsResident() throws {
        let legacy = TextRequest(prompt: "hello")
        let data = try JSONEncoder().encode(legacy)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["loadingStrategy"] == nil)
        #expect(try JSONDecoder().decode(TextRequest.self, from: data).loadingStrategy == nil)
        let selected = TextRequest(prompt: "hello", loadingStrategy: .ssdLayered)
        #expect(try JSONDecoder().decode(TextRequest.self,
            from: JSONEncoder().encode(selected)).loadingStrategy == .ssdLayered)
    }

    private let officialProcessor = Data("""
        {"processor_class":"Qwen3VLProcessor","image_processor_type":"Qwen2VLImageProcessorFast",
         "patch_size":16,"merge_size":2,"temporal_patch_size":2,
         "image_mean":[0.5,0.5,0.5],"image_std":[0.5,0.5,0.5],
         "size":{"shortest_edge":65536,"longest_edge":16777216}}
        """.utf8)

    @Test func nestedBudgetAndExplicitOverride() throws {
        let source = try QwenVLMProcessorConfiguration.normalized(officialProcessor, overrides: nil)
        #expect(source.minimum == 65_536 && source.maximum == 16_777_216)
        let object = try QwenVLMModelInventory.object(source.data)
        #expect(try QwenVLMModelInventory.integer(object, "min_pixels") == 65_536)
        #expect(try QwenVLMModelInventory.integer(object, "max_pixels") == 16_777_216)
        let override = try QwenVLMProcessorConfiguration.normalized(
            officialProcessor, overrides: TextVisualProcessing(minimumPixels: 100_000, maximumPixels: 1_000_000))
        #expect(override.minimum == 100_000 && override.maximum == 1_000_000)
    }

    @Test func conflictingTopLevelBudgetFails() throws {
        var object = try QwenVLMModelInventory.object(officialProcessor)
        object["min_pixels"] = 3136
        #expect(throws: (any Error).self) {
            try QwenVLMProcessorConfiguration.normalized(JSONSerialization.data(withJSONObject: object), overrides: nil)
        }
    }

    @Test func configurationIntegersRejectBooleanFractionAndOversize() throws {
        for source in ["{\"n\":true}", "{\"n\":1.0}",
                       "{\"n\":1.5}", "{\"n\":9223372036854775808}"] {
            let object = try QwenVLMModelInventory.object(Data(source.utf8))
            #expect(throws: (any Error).self) {
                _ = try QwenVLMModelInventory.integer(object, "n")
            }
        }
        let zero = try QwenVLMModelInventory.object(Data("{\"n\":0}".utf8))
        #expect(try QwenVLMModelInventory.integer(zero, "n") == 0)
        #expect(throws: (any Error).self) {
            _ = try QwenVLMModelInventory.object(Data("{\"n\":1,\"n\":2}".utf8))
        }
    }

    @Test func modelIdentityUsesBothNestedDimensions() throws {
        for (hidden, layers, expected) in [(4096, 32, "9B"), (5120, 64, "27B")] {
            let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath()
                .appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let config: [String: Any] = [
            "architectures": ["Qwen3_5ForConditionalGeneration"], "model_type": "qwen3_5",
            "text_config": ["model_type": "qwen3_5_text", "hidden_size": hidden,
                            "output_gate_type": expected == "9B" ? "sigmoid" : "swish",
                            "num_hidden_layers": layers, "max_position_embeddings": 262144,
                            "vocab_size": 248320, "head_dim": 256, "num_key_value_heads": 4,
                            "num_attention_heads": expected == "9B" ? 16 : 24,
                            "intermediate_size": expected == "9B" ? 12288 : 17408,
                            "linear_num_value_heads": expected == "9B" ? 32 : 48,
                            "full_attention_interval": 4,
                            "layer_types": (0..<layers).map { ($0 + 1) % 4 == 0 ? "full_attention" : "linear_attention" },
                            "dtype": "bfloat16"],
            "vision_config": ["model_type": "qwen3_5", "out_hidden_size": hidden,
                              "patch_size": 16, "spatial_merge_size": 2,
                              "temporal_patch_size": 2, "depth": 27,
                              "hidden_size": 1152, "intermediate_size": 4304,
                              "num_heads": 16, "num_position_embeddings": 2304,
                              "in_channels": 3]
            ]
            try JSONSerialization.data(withJSONObject: config).write(to: root.appendingPathComponent("config.json"))
            try officialProcessor.write(to: root.appendingPathComponent("preprocessor_config.json"))
            try Data("{}".utf8).write(to: root.appendingPathComponent("tokenizer.json"))
            try Data("{}".utf8).write(to: root.appendingPathComponent("tokenizer_config.json"))
            try Data(repeating: 1, count: 16).write(to: root.appendingPathComponent("a.safetensors"))
            #expect(try QwenVLMModelInventory.validateModel(at: root).size == expected)
        }
    }

    @Test func outputGateTypeMustMatchKnownModelSize() throws {
        try QwenVLMModelInventory.validateOutputGateType([:], size: "9B")
        try QwenVLMModelInventory.validateOutputGateType(["output_gate_type": "sigmoid"], size: "9B")
        try QwenVLMModelInventory.validateOutputGateType(["output_gate_type": "swish"], size: "27B")
        for (size, gate) in [("9B", "unknown"), ("9B", "swish"),
                             ("27B", "sigmoid"), ("27B", "unknown")] {
            #expect(throws: (any Error).self) {
                try QwenVLMModelInventory.validateOutputGateType(["output_gate_type": gate], size: size)
            }
        }
        #expect(throws: (any Error).self) {
            try QwenVLMModelInventory.validateOutputGateType([:], size: "27B")
        }
    }

    @Test func privateCopyProtectsOriginalAndDetectsMutation() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        let model = root.appendingPathComponent("model")
        let artifacts = root.appendingPathComponent("artifacts")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("clip.mp4")
        let bytes = Data("0123456789abc".utf8)
        try bytes.write(to: source)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let request = TextRequest(prompt: "clip", video: TextVideoReference(
            url: source, byteCount: UInt64(bytes.count), contentSHA256: digest, durationSeconds: 1))
        let snapshot = try QwenVLMInputSnapshot.freeze(request, in: artifacts, modelDirectory: model)
        defer { try? snapshot.removePrivateFiles() }
        #expect(try Data(contentsOf: snapshot.video!.privateURL) == bytes)
        try snapshot.verifyOriginals()
        try Data("mutated-source".utf8).write(to: source)
        do { try snapshot.verifyOriginals(); Issue.record("Changed input was accepted") }
        catch InferenceFailure.inputIntegrityChanged { }
        catch { Issue.record("Mutation must not be hidden by cancellation: \(error)") }
        #expect(try Data(contentsOf: snapshot.video!.privateURL) == bytes)
    }

    @Test func failedFreezeKeepsOriginalAndCleansOwnedPartialCopy() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        let model = root.appendingPathComponent("model")
        let artifacts = root.appendingPathComponent("artifacts")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("clip.mp4")
        let bytes = Data("original-video".utf8)
        try bytes.write(to: source)
        let wrongDigest = String(repeating: "0", count: 64)
        let request = TextRequest(prompt: "clip", video: TextVideoReference(
            url: source, byteCount: UInt64(bytes.count), contentSHA256: wrongDigest, durationSeconds: 1))
        #expect(throws: (any Error).self) {
            try QwenVLMInputSnapshot.freeze(request, in: artifacts, modelDirectory: model)
        }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: artifacts.path).isEmpty)
    }

    @Test func attentionLayoutRejectsCrashAndWrongArchitecture() throws {
        let expected = (0..<32).map { ($0 + 1) % 4 == 0 ? "full_attention" : "linear_attention" }
        #expect(try QwenVLMModelInventory.validAttentionLayout(["layer_types": expected], layers: 32))
        #expect(try QwenVLMModelInventory.validAttentionLayout(
            ["layer_types": expected, "full_attention_interval": 4], layers: 32))
        for interval in [0, 3, 5] {
            #expect(try !QwenVLMModelInventory.validAttentionLayout(
                ["layer_types": expected, "full_attention_interval": interval], layers: 32))
        }
        var wrong = expected
        wrong[0] = "full_attention"
        #expect(try !QwenVLMModelInventory.validAttentionLayout(["layer_types": wrong], layers: 32))
        #expect(try !QwenVLMModelInventory.validAttentionLayout(
            ["layer_types": Array(repeating: "full_attention", count: 32)], layers: 32))
    }

    @Test func invalidImageNormalizationFailsBeforeProcessorLoad() throws {
        for (key, value) in [
            ("image_mean", [0.5, 0.5]),
            ("image_std", [0.5, 0.5]),
            ("image_std", [0.5, 0.0, 0.5]),
        ] {
            var object = try QwenVLMModelInventory.object(officialProcessor)
            object[key] = value
            #expect(throws: (any Error).self) {
                try QwenVLMProcessorConfiguration.normalized(
                    JSONSerialization.data(withJSONObject: object), overrides: nil)
            }
        }
    }

    @Test func privateCleanupPreservesUnknownAndReplacementEntries() throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["D_TEST_TEMP_DIR"] ?? NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        let model = root.appendingPathComponent("model")
        let artifacts = root.appendingPathComponent("artifacts")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("clip.mp4")
        let bytes = Data("original-video".utf8)
        try bytes.write(to: source)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let request = TextRequest(prompt: "clip", video: TextVideoReference(
            url: source, byteCount: UInt64(bytes.count), contentSHA256: digest, durationSeconds: 1))
        let snapshot = try QwenVLMInputSnapshot.freeze(request, in: artifacts, modelDirectory: model)
        let unknown = snapshot.directory.appendingPathComponent("unowned")
        try Data("keep".utf8).write(to: unknown)
        #expect(throws: (any Error).self) { try snapshot.removePrivateFiles() }
        #expect(try Data(contentsOf: unknown) == Data("keep".utf8))
        #expect(try Data(contentsOf: snapshot.video!.privateURL) == bytes)
        try FileManager.default.removeItem(at: unknown)
        let held = artifacts.appendingPathComponent("held")
        try FileManager.default.moveItem(at: snapshot.directory, to: held)
        try FileManager.default.createDirectory(at: snapshot.directory, withIntermediateDirectories: false)
        let replacement = snapshot.directory.appendingPathComponent("replacement")
        try Data("keep replacement".utf8).write(to: replacement)
        #expect(throws: (any Error).self) { try snapshot.removePrivateFiles() }
        #expect(try Data(contentsOf: replacement) == Data("keep replacement".utf8))
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func suppliedVideoFramesKeepCountOrderAndTimestamps() async throws {
        let timestamps = [0, 0.5, 1, 1.5].map { CMTime(seconds: $0, preferredTimescale: 600) }
        let frames = timestamps.enumerated().map { index, time in
            UserInput.VideoFrame(
                frame: CIImage(color: CIColor(red: CGFloat(index) / 4, green: 0, blue: 0))
                    .cropped(to: CGRect(x: CGFloat(index), y: 0, width: 2, height: 2)),
                timeStamp: time)
        }
        var observedOrigins = [Int]()
        let processed = try await MediaProcessing.asProcessedSequence(
            .frames(frames), targetFPS: { _ in 2 }, maxFrames: 4,
            preserveSuppliedFrames: true) { frame in
                observedOrigins.append(Int(frame.frame.extent.origin.x))
                return frame
            }
        #expect(processed.frames.count == 4)
        #expect(processed.timestamps == timestamps)
        #expect(observedOrigins == [0, 1, 2, 3])
        await #expect(throws: (any Error).self) {
            _ = try await MediaProcessing.asProcessedSequence(
                .frames(frames), targetFPS: { _ in 2 }, maxFrames: 3,
                preserveSuppliedFrames: true)
        }
        let reversed = [frames[1], frames[0]]
        await #expect(throws: (any Error).self) {
            _ = try await MediaProcessing.asProcessedSequence(
                .frames(reversed), targetFPS: { _ in 2 }, maxFrames: 4,
                preserveSuppliedFrames: true)
        }
        let cancelled = Task<Void, Error> {
            let cancelledFrames = (0..<4).map { index in
                UserInput.VideoFrame(
                    frame: CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2)),
                    timeStamp: CMTime(value: Int64(index), timescale: 2))
            }
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await MediaProcessing.asProcessedSequence(
                .frames(cancelledFrames), targetFPS: { _ in 2 }, maxFrames: 4,
                preserveSuppliedFrames: true)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
