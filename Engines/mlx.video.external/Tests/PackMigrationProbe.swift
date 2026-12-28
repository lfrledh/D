@testable import DAdapterPackVideoEngine
import DCore
import DInference
import Foundation
import Testing
@testable import DMLXBackend

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["D_PACK_COMPARE"] != nil))
struct PackMigrationProbe {
    @Test func frozenParametersAndRun() async throws {
        let env = ProcessInfo.processInfo.environment
        let dest = URL(fileURLWithPath: try #require(env["D_PACK_COMPARE"]))
        let engine = URL(fileURLWithPath: try #require(env["D_TEST_REAL_VIDEO_ENGINE"]))
        let root = dest.deletingPathExtension()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let owner = try #require(UUID(uuidString: "D49106BA-EB4C-47F4-86BA-90785031E0A2"))
        var data = Data()
        for profile in ExternalVideoExecutionProfile.allCases {
            let native = profile == .h3BF16Full
            let backend = try ExternalVideoBackend(configuration: .init(profile: profile,
                pythonExecutable: URL(fileURLWithPath: try #require(env["D_TEST_PACK_PYTHON"])),
                providerScript: engine.appendingPathComponent("provider/app_video_driver.py"),
                h3Executable: native ? engine.appendingPathComponent("native/h3") : nil,
                h3Shader: native ? engine.appendingPathComponent("native/h3_shaders.metal") : nil,
                artifactDirectory: root, timeoutSeconds: 3600, cancellationGraceSeconds: 5))
            let digest = DChecksum.sha256(try encoder.encode(ExternalVideoModelManifest(profile: profile)))
            for (stream, edge) in [(true,false),(false,true),(true,true)] {
                let video = VideoRequest(prompt: "A red ceramic cup on a wooden table, steady camera, natural light.",
                    negativePrompt: edge && !native ? "blurry" : "", width: edge ? 512 : 256, height: 256,
                    frameCount: native ? (edge ? 39 : 22) : (edge ? 49 : 9),
                    frameRate: edge && !native ? .init(numerator: 24000, denominator: 1001) : .init(numerator: 24),
                    steps: edge ? 30 : 2, guidanceScale: edge && !native ? 3.25 : 1,
                    scheduleShift: 1, seed: edge ? profile.maximumSeed : 42, executionProfile: profile.reference,
                    adapterOptions: native ? .h3(streamWeights: stream) :
                        .ltx(streamWeights: stream, spatiotemporalGuidance: edge ? 1.25 : 0))
                let model = ModelReference(directory: root, revision: profile.modelIdentity)
                let value = InferenceRequest(id: owner, model: model, input: .video(video), memoryBudgetBytes: 12 << 30)
                try value.validate()
                guard case .declared(let call) = try backend.projected(value).input else {
                    Issue.record("Missing registered route"); return
                }
                let source = try PackVideoEngine.video(call, profile: profile, stream: call.method == .streaming)
                #expect(source == video)
                if !native && edge {
                    var invalid = call.parameters
                    invalid["seed"] = .number(4_294_967_296)
                    let spec = try #require(backend.declarations.first)
                    #expect(throws: InferenceFailure.self) {
                        try spec.invocation(for: .video, inputs: call.inputs, parameters: invalid,
                                            method: call.method, outputDirectory: root)
                    }
                }
                data.append(try encoder.encode(ExternalVideoWireRequest(id: owner, profile: profile, video: source, manifestSHA256: digest)))
                data.append(10)
                if env["D_TEST_REAL_VIDEO_PROFILE"] == profile.rawValue, !edge {
                    let installed = try await backend.validateModel(at: URL(fileURLWithPath: try #require(env["D_TEST_REAL_VIDEO_PACK"])))
                    let job = InferenceRequest(id: owner, model: installed, input: .video(video), memoryBudgetBytes: 12 << 30)
                    let bytes = try await backend.estimate(job).peakBytes
                    print("pack budget \(bytes)")
                    #expect(bytes <= 12 << 30)
                    do {
                        let result = try await backend.execute(job) { _ in }
                        await backend.release()
                        #expect(result.artifacts.count == 1)
                        #expect(result.metadata["profile"] == profile.rawValue)
                        #expect(result.metadata["streamWeights"] == "true")
                    } catch {
                        await backend.release()
                        throw error
                    }
                }
            }
        }
        try data.write(to: dest, options: .withoutOverwriting)
    }
}
