@testable import DAdapterTextEngine
import Foundation
import DInference
import DRuntime
import Testing
@testable import DMLXBackend

@Suite(.serialized)
struct TextMigrationProbe {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_TEXT_RUN_SEED"] != nil))
    func replaySeed() async throws {
        let env = ProcessInfo.processInfo.environment
        let seed = try #require(env["D_TEST_TEXT_RUN_SEED"].flatMap(UInt64.init))
        let directory = URL(fileURLWithPath: try #require(env["D_TEST_MODEL_DIR"]), isDirectory: true)
        let url = URL(fileURLWithPath: try #require(env["D_TEST_TEXT_RECORD"]))
        let trace = MLXTestTrace()
        let engine = try TextEngine(configuration: .init(), nextSeed: { seed }, observer: { await trace.lifecycle($0) })
        let host = try MLXTextBackend(engine: engine)
        let request = InferenceRequest(model: .init(directory: directory, revision: try #require(env["D_QWEN2_REVISION"])),
            input: .text(.init(prompt: "What is 12 plus 13? Reply with the number only.", maxTokens: 32,
                               temperature: 0, topP: 1)), memoryBudgetBytes: 12 * 1024 * 1024 * 1024)
        let runtime = try InferenceRuntime(backends: [host], configuration: .init(memoryBudgetBytes: 12 * 1024 * 1024 * 1024))
        let run = try await runtime.submit(request, backendID: host.descriptor.id)
        let result = try requireCompleted(await collectMLXRun(run, trace: trace))
        let answer = try #require(result.textResponse)
        #expect(result.metadata["randomSeed"] == String(seed))
        #expect(answer.rawText == answer.finalText)
        #expect(answer.finishReason == .stop)
        let last = try #require(await trace.events(for: request.id).last)
        #expect(last.phase == .released)
        try JSONEncoder().encode(result).write(to: url, options: .withoutOverwriting)
        print("D_TEXT_RUN \(seed) release=\(last.memory.activeBytes)")
        await runtime.shutdown()
    }

    struct Snapshot: Codable {
        let revision: String
        let input: TextRequest
        let estimated, weightBytes: UInt64
        let context, promptLimit, cache: Int
        let profile: ExecutionProfileReference
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_IMAGE_RECORD"] != nil))
    func capture() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["D_TEST_IMAGE_RECORD"])
        let root = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_FILES"]))
        let config = MLXBackendConfiguration()
        let host = try MLXTextBackend(configuration: config)
        var rows: [Snapshot] = []
        for (folder, revision) in [
            ("0.5", "a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3"),
            ("1.5", "8b403126fc14f14cfc99bb4cfa72ecbc129ea677"),
            ("7", "c26a38f6a37d0a51b4e9a1eb3026530fa35d9fed"),
            ("32", "2938092373e5f97b95538884112085364c2da315")
        ] {
            let url = root.appendingPathComponent("Qwen2.5-\(folder)B-Instruct-4bit", isDirectory: true)
            for mode in [TextLoadingStrategy.resident, .ssdLayered] {
                let full = mode == .resident
                let original = TextRequest(prompt: "What is 12 plus 13? Reply with the number only.",
                    maxTokens: full ? 32 : 127, temperature: full ? 0 : 0.71, topP: full ? 1 : 0.95,
                    execution: full ? nil : .init(profile: host.executionCapability.profile, maximumPromptTokens: 1024),
                    loadingStrategy: mode, topK: full ? nil : 20, minP: full ? nil : 0,
                    presencePenalty: full ? nil : 1.5, repetitionPenalty: full ? nil : 1)
                let request = InferenceRequest(model: .init(directory: url, revision: revision, installationID: UUID()),
                    input: .text(original), memoryBudgetBytes: 12 * 1024 * 1024 * 1024)
                let peak = try await host.estimate(request)
                let bound = try host.projected(request)
                guard case let .declared(call) = bound.input,
                      let spec = host.declarations.first(where: { $0.id == call.modelID }) else {
                    throw InferenceFailure.invalidRequest("Not dispatched")
                }
                let untrusted = try call.withTextWorkspace(root.appendingPathComponent("not-a-task"))
                #expect(try host.projected(bound.replacingInput(.declared(untrusted))) == bound)
                let job = try EngineJob(request: bound, declaration: spec, seal: "projection")
                let decoded = try await host.implementation.arguments(for: job, mode: call.residency)
                guard case .text(let input) = decoded.input else { throw InferenceFailure.invalidRequest("Missing text") }
                #expect(input == original)
                if full {
                    let plan = try #require(try await host.lowMemoryPlans(for: request).first)
                    try await host.validate(plan, for: request)
                    _ = try await host.estimate(plan.request)
                    try await host.validate(plan, for: request)
                }
                let inventory = try LocalModelInventory.inspect(request, limits: config)
                #expect(peak.peakBytes == inventory.estimatedPeakBytes)
                rows.append(.init(revision: revision, input: input, estimated: peak.peakBytes,
                    weightBytes: inventory.weightBytes, context: inventory.contextLimit, promptLimit: inventory.maximumPromptTokens,
                    cache: config.cacheLimitBytes, profile: inventory.profile))
                await host.release()
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(rows).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}
