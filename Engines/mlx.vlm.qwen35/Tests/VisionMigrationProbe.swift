@testable import DAdapterVisionTextEngine
import DInference
import DRuntime
import Foundation
import Testing
@testable import DMLXBackend

@Suite(.serialized)
struct VisionMigrationProbe {
    struct Record: Codable {
        let revision: String
        let input: TextRequest
        let peak: UInt64?
        let margin: UInt64?
        let context: [String: String]
    }
    struct Run: Codable {
        let streamed: String
        let response: TextResponse
        let stop: String
        let inputTokens, outputTokens: String
    }

    @Test func emptyToolsRemainDistinctFromOmitted() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let host = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: root))
        for spec in host.declarations where spec.offered {
            let model = ModelReference(directory: root, revision: spec.revision, installationID: UUID())
            for tools: [TextToolDefinition]? in [nil, []] {
                let input = TextRequest(prompt: "", messages: [.init(role: .user, parts: [.text("hello")])],
                                        tools: tools, loadingStrategy: .resident)
                let request = InferenceRequest(model: model, input: .text(input))
                let projected = try host.projected(request)
                let job = try EngineJob(request: projected, declaration: spec, seal: "projection")
                let bound = try await host.implementation.arguments(for: job, mode: .full)
                #expect(bound.input == request.input)
                #expect(throws: InferenceFailure.self) {
                    _ = try spec.invocation(for: .text, inputs: ["messages": []], parameters: [:], outputDirectory: root)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_IMAGE_RECORD"] != nil))
    func capture() async throws {
        final class Anchor {}
        let testBundle = Bundle(for: Anchor.self)
        try #require(testBundle.resourceURL != nil)
        print("probe bundle", testBundle.bundleURL.lastPathComponent)
        let env = ProcessInfo.processInfo.environment
        let path = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_RECORD"]))
        let modelRoot = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_FILES"]))
        let dir = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]), isDirectory: true)
        let trace = MLXTestTrace()
        let host = try MLXQwenVLMBackend(configuration: .init(artifactDirectory: dir), observer: { await trace.lifecycle($0) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        var rows = [Record]()
        let revision9 = "8b2b98c00a6b4d291155e4890773ca8f769aee53"
        let revision27 = "10c35caafbb80f7dc6a7a432cdd11af10a6d4818"
        for (folder, revision, size) in [
            ("Qwen3.5-9B-4bit", revision9, "9B"),
            ("release-qwen35-9b-bf16", "c202236235762e1c871ad0ccb60c8ee5ba337b9a", "9B"),
            ("release-qwen38-27b-bf16", "1d4bf0f2ff6012fd82039f2fa52739d0dd7c60c0", "27B"),
            ("Qwen3.8-27B-4bit", revision27, "27B")
        ] {
            let url = modelRoot.appendingPathComponent(folder, isDirectory: true)
            let file = TextImageReference(url: dir.appendingPathComponent("test.png"), width: 64,
                height: 48, byteCount: 1024, contentSHA256: String(repeating: "1", count: 64))
            let clip = TextVideoReference(url: dir.appendingPathComponent("test.mp4"), byteCount: 2222,
                contentSHA256: String(repeating: "2", count: 64), durationSeconds: 1.1)
            let controls = TextVisualProcessing(minimumPixels: 16384, maximumPixels: 262144, maximumVideoFrames: 16)
            let thinking = TextThinkingOptions(enableThinking: true, reasoningEffort: size == "9B" ? nil : .medium,
                preserveThinking: size == "9B" ? nil : true, thinkingBudgetTokens: 37)
            let profile = TextExecutionSelection(profile: host.executionCapability.profile, maximumPromptTokens: 1024)
            let requests = [
                TextRequest(prompt: "Return only this JSON object, no explanation: {\"answer\":42,\"ok\":true}",
                    maxTokens: 256, temperature: 0, execution: profile, thinking: .init(enableThinking: false),
                    seed: 42, loadingStrategy: .resident),
                TextRequest(prompt: "", maxTokens: 128, temperature: 1, execution: profile, visualProcessing: controls,
                    messages: [.init(role: .user, parts: [.text("Read these"), .image(file), .video(clip)])],
                    thinking: thinking, seed: .max, loadingStrategy: .ssdLayered,
                    topK: 20, minP: 0, presencePenalty: 1.5, repetitionPenalty: 1),
                TextRequest(prompt: "compare", maxTokens: 55, temperature: 0.33, topP: 0.92, images: [file, file],
                    video: clip, visualProcessing: controls, seed: 0, loadingStrategy: .resident)
            ]
            for (i, original) in requests.enumerated() {
                let request = InferenceRequest(model: .init(directory: url, revision: revision, installationID: UUID()),
                    input: .text(original), memoryBudgetBytes: 12 * 1024 * 1024 * 1024)
                let projected = try host.projected(request)
                guard case .declared(let call) = projected.input,
                      let spec = host.declarations.first(where: { $0.id == call.modelID }) else {
                    throw InferenceFailure.invalidRequest("Missing projection")
                }
                let job = try EngineJob(request: projected, declaration: spec, seal: "projection")
                let decoded = try await host.implementation.arguments(for: job, mode: call.residency)
                guard case let .text(input) = decoded.input else { throw InferenceFailure.invalidRequest("Missing input") }
                #expect(original == input)
                let context = try QwenMessageMapping.context(for: input.thinking, modelSize: size)
                let peak = revision == revision27 ? nil : try await host.estimate(request)
                rows.append(.init(revision: revision, input: input, peak: peak?.peakBytes,
                                  margin: peak?.safetyMarginBytes, context: context.mapValues { String(describing: $0) }))
                if revision == revision9 && i == 0 && env["D_TEST_VISION_EXECUTE"] == "1" {
                    let runtime = try InferenceRuntime(backends: [host],
                        configuration: .init(memoryBudgetBytes: 12 * 1024 * 1024 * 1024))
                    let run = try await runtime.submit(request, backendID: host.descriptor.id)
                    var output = ""
                    for try await item in run.events { if let text = item.safeTextDelta { output += text } }
                    let result = try await run.outcome()
                    guard case .completed(let value) = result else { Issue.record("Failed: \(result)"); return }
                    let record = try Run(streamed: output, response: #require(value.textResponse),
                        stop: #require(value.metadata["stopReason"]), inputTokens: #require(value.metadata["promptTokens"]),
                        outputTokens: #require(value.metadata["generationTokens"]))
                    let end = try #require(await trace.events(for: request.id).last)
                    #expect(end.phase == .released && end.memory.activeBytes == 0)
                    print("D_VISION_RUN peak=\(end.memory.peakBytes) release=\(end.memory.activeBytes)")
                    try encoder.encode(record).write(to: path.appendingPathExtension("run"), options: .withoutOverwriting)
                    await runtime.shutdown()
                }
                await host.release()
            }
        }
        try encoder.encode(rows).write(to: path, options: .withoutOverwriting)
    }
}
