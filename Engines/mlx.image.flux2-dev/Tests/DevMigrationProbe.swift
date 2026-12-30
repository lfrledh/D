import DFlux2Support
@testable import DAdapterDevImageEngine
import DInference
import DRuntime
import Foundation
import Testing
@testable import DMLXBackend

@Suite(.serialized)
struct DevMigrationProbe {
    struct Snapshot: Codable {
        let input: ImageRequest
        let peak, margin, weights: UInt64
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_IMAGE_RECORD"] != nil))
    func capture() async throws {
        final class Anchor {}
        try #require(Bundle(for: Anchor.self).resourceURL != nil)
        let env = ProcessInfo.processInfo.environment
        let target = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_RECORD"]))
        let out = target.deletingPathExtension().appendingPathExtension("outputs")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let model = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_FILES"]))
            .appendingPathComponent("release-flux2-dev-bf16", isDirectory: true)
        let temp = URL(fileURLWithPath: try #require(env["D_TEST_TEMP_DIR"]), isDirectory: true)
        let trace = MLXTestTrace()
        let host = try MLXFluxDevBackend(configuration: .init(artifactDirectory: out, profile: .flux2Dev),
            observer: { await trace.lifecycle($0) })
        let profile = host.executionCapability.profile
        let references = [1, 2].map { i in
            ImageReference(url: temp.appendingPathComponent("ref-\(i).rgb"),
                sha256: String(repeating: "\(i)", count: 64), byteCount: 196608, width: 256, height: 256)
        }
        let samples = [
            ImageRequest(prompt: "A lighthouse at dawn", width: 256, height: 256, steps: 1,
                guidanceScale: 4, seed: 42, executionProfile: profile, loadingStrategy: .ssdLayered),
            ImageRequest(prompt: "暮色", width: 832, height: 480, steps: 50,
                guidanceScale: 3.5, seed: .max, executionProfile: profile, loadingStrategy: .staged),
            ImageRequest(prompt: "two images", width: 512, height: 512, steps: 20,
                guidanceScale: 0.7, seed: 0, executionProfile: profile, referenceImages: references, loadingStrategy: .ssdLayered)
        ]
        var rows = [Snapshot]()
        for original in samples {
            let request = InferenceRequest(model: .init(directory: model, revision: MLXFluxDevBackend.revision),
                input: .image(original), memoryBudgetBytes: 12 * 1_073_741_824)
            guard case .declared(let frozen) = try host.projected(request).input else {
                throw InferenceFailure.invalidRequest("Missing projection")
            }
            let input = try NativeImageParameters.arguments(frozen, residency: frozen.residency)
            #expect(input == original)
            let inventory = try LocalFluxDevInventory.inspect(request)
            let value = try await host.estimate(request)
            rows.append(.init(input: input, peak: value.peakBytes, margin: value.safetyMarginBytes,
                              weights: inventory.weightBytes))
            await host.release()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(rows).write(to: target, options: .withoutOverwriting)
        guard env["D_TEST_DEV_EXECUTE"] == "1" else { return }
        let runtime = try InferenceRuntime(backends: [host],
            configuration: .init(memoryBudgetBytes: 12 * 1_073_741_824))
        let request = InferenceRequest(model: .init(directory: model, revision: MLXFluxDevBackend.revision),
            input: .image(samples[0]), memoryBudgetBytes: 12 * 1_073_741_824)
        let run = try await runtime.submit(request, backendID: host.descriptor.id)
        for try await _ in run.events {}
        guard case .completed(let result) = await run.outcome() else {
            Issue.record("Generation failed: \(await run.outcome())")
            return
        }
        let file = try #require(result.artifacts.first)
        let end = try #require(await trace.events(for: request.id).last)
        #expect(end.phase == .released && end.memory.activeBytes == 0)
        print("D_DEV_RUN peak=\(end.memory.peakBytes) release=\(end.memory.activeBytes)")
        try Data(contentsOf: file.url).write(to: target.appendingPathExtension("run"), options: .withoutOverwriting)
        await runtime.shutdown()
    }
}
