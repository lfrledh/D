@testable import DAdapterWanEngine
import DInference
import DRuntime
@testable import DMLXBackend
import Foundation
import Testing

@Suite("Wan fixed wire and actual RGB frames")
struct WanMigrationProbe {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_WAN_RECORD"] != nil))
    func compare() async throws {
        let env = ProcessInfo.processInfo.environment
        let url = URL(fileURLWithPath: try #require(env["D_TEST_WAN_RECORD"]))
        let root = url.deletingPathExtension().appendingPathExtension("outputs")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let model = ModelReference(directory: URL(fileURLWithPath: try #require(env["D_TEST_WAN_DIRECTORY"])),
                                   revision: VideoBackendConfiguration.revision)
        let directory = URL(fileURLWithPath: try #require(env["D_TEST_WAN_ENGINE"]))
        let limit: UInt64 = 12 * 1_073_741_824
        let host = try MLXVideoBackend(configuration: .init(
            pythonExecutable: URL(fileURLWithPath: try #require(env["D_TEST_WAN_PYTHON"])),
            providerScript: directory.appendingPathComponent("provider/d_video_run.py"),
            artifactDirectory: root, memoryLimitBytes: limit))
        let owner = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000031"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var record = Data()
        var run: (InferenceRequest, InferenceExecutionPlan)?
        for (w, h, count, steps, n, d, guidance, shift, seed) in [
            (64, 48, 5, 1, 16, 1, Float(6), Float(8), UInt64(42)),
            (512, 512, 17, 50, 24_000, 1001, 5.25, 7.5, 43),
            (832, 480, 17, 50, 16, 1, 6.125, 8, UInt64(UInt32.max))
        ] {
            let video = VideoRequest(prompt: "A red square moves right.", negativePrompt: "blurry",
                width: w, height: h, frameCount: count, frameRate: .init(numerator: Int32(n), denominator: Int32(d)),
                steps: steps, guidanceScale: guidance, scheduleShift: shift, seed: seed,
                executionProfile: VideoBackendConfiguration.profile, adapterOptions: .wan(streamWeights: false))
            let request = InferenceRequest(id: owner, model: model, input: .video(video), memoryBudgetBytes: limit,
                                           loadingSelection: .automatic)
            _ = try await host.estimate(request)
            let plan = try #require(try await host.lowMemoryPlans(for: request).first)
            try await host.validate(plan, for: request)
            #expect(plan.method == .streaming && plan.strategyVersion == 3)
            for frozen in [request, plan.request] {
                guard case .declared(let call) = try host.projected(frozen).input else { throw InferenceFailure.invalidResourceEstimate }
                let source = try WanEngine.video(call)
                let estimate = try await host.estimate(frozen)
                record.append(try encoder.encode(VideoWireRequest(id: owner, video: source, memoryLimitBytes: limit)))
                record.append(Data("\n\(estimate.peakBytes)\n".utf8))
            }
            if w == 64 { run = (request, plan) }
        }
        try record.write(to: url, options: .withoutOverwriting)
        let selected = try #require(run)
        _ = try await host.estimate(selected.0)
        _ = try await host.estimate(selected.1.request)
        do {
            let result = try await host.execute(selected.1, for: selected.0) { _ in }
            await host.release()
            #expect(result.artifacts.count == 1)
            #expect(result.metadata["precision"] == "T5/DiT BF16 with original FP32 tensors; VAE FP32")
        } catch {
            await host.release()
            throw error
        }
    }
}
