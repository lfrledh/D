@testable import DAdapterPitchEngine
import CryptoKit
import DInference
import Foundation
import Testing
@testable import DMLXBackend

struct PitchMigrationProbe {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_PITCH_RECORD"] != nil))
    func capture() async throws {
        let env = ProcessInfo.processInfo.environment
        let target = URL(fileURLWithPath: try #require(env["D_TEST_PITCH_RECORD"]))
        let base = target.deletingPathExtension().appendingPathExtension("outputs")
        let engine = URL(fileURLWithPath: try #require(env["D_TEST_PITCH_ENGINE"]), isDirectory: true)
        let model = URL(fileURLWithPath: try #require(env["D_PITCH_MODEL_DIRECTORY"]), isDirectory: true)
        let reference = try PitchAnalysisBackend.validateModel(at: model)
        var record = Data()
        for (count, frequency) in [(256, 0), (32_000, 440), (16_000, 0)] {
            let root = base.appendingPathComponent("tasks-\(count)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let input = base.appendingPathComponent("input-\(count).f32")
            let samples = (0..<count).map { Float(0.5 * sin(2 * Double.pi * Double(frequency * $0) / 16_000)) }
            let bytes = samples.withUnsafeBytes { Data($0) }
            try bytes.write(to: input, options: .withoutOverwriting)
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let owner = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000020"))
            let document = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000021"))
            let identity = PitchSourceIdentity(assetID: owner, documentID: document, documentRevision: 7,
                contentSHA256: sha, sampleRate: 16_000, frameCount: Int64(count), startFrame: 0, endFrame: Int64(count))
            let pitch = PitchAnalysisRequest(source: identity, inputURL: input, inputSHA256: sha, sampleCount: count)
            let request = InferenceRequest(id: owner, model: reference, input: .pitch(pitch))
            let host = try PitchAnalysisBackend(configuration: .init(
                pythonExecutable: URL(fileURLWithPath: try #require(env["D_PITCH_PYTHON_EXECUTABLE"])),
                providerScript: engine.appendingPathComponent("provider/d_pitch_analysis_backend.py"),
                bundledCore: engine.appendingPathComponent("python/lib/python3.12/site-packages/swift_f0/core.py"),
                artifactDirectory: root))
            let estimate = try await host.estimate(request)
            guard case .declared(let call) = try host.projected(request).input else {
                throw InferenceFailure.invalidRequest("Missing pitch invocation")
            }
            let source = try PitchEngine.source(call)
            #expect(pitch == source)
            if count == 256 {
                let spec = try #require(host.declarations.first)
                let inspected = try await host.implementation.inspect(reference, residency: .full, declaration: spec)
                let tiny = InferenceRequest(id: owner, model: reference, input: .declared(call), memoryBudgetBytes: 1)
                let job = try EngineJob(request: tiny, declaration: spec, seal: inspected.seal, access: .folder(model))
                do {
                    _ = try await host.implementation.run(job, declaration: spec) { _ in }
                    Issue.record("Direct execution ignored budget")
                } catch InferenceFailure.invalidResourceEstimate {}
                await host.implementation.release()
                #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
            }
            let encoded = try PitchEngine.encodeRequest(requestID: owner, pitch: source,
                modelDirectory: model, runDirectory: root)
            record.append(Data(String(decoding: encoded, as: UTF8.self)
                .replacingOccurrences(of: base.path, with: "/isolated").utf8))
            record.append(Data("\n\(estimate.peakBytes)\n".utf8))
            let result = try await host.execute(request) { _ in }
            await host.release()
            let file = try #require(result.artifacts.first)
            let data = try Data(contentsOf: file.url)
            try data.write(to: target.appendingPathExtension("run\(count)"), options: .withoutOverwriting)
            // Compare a genuine installed declaration and a separately reserved output,
            // without removing or reusing the original run directory.
            let installed = ModelReference(directory: model, revision: reference.revision, installationID: UUID())
            let folder = root.appendingPathComponent(owner.uuidString + "-" + UUID().uuidString, isDirectory: true)
            let spec = try #require(host.declarations.first { $0.id == call.modelID })
            let invocation = try spec.invocation(for: .pitch, inputs: ["audio": [.analysis(pitch)]],
                                                 parameters: [:], outputDirectory: folder)
            let direct = try InferenceRequest.freeze(id: owner, model: installed, input: .declared(invocation))
            #expect(try await host.estimate(direct) == estimate)
            let produced = try await host.execute(direct) { _ in }
            await host.release()
            let separate = try #require(produced.artifacts.first)
            #expect(separate.url.deletingLastPathComponent().path == folder.path)
            #expect(try Data(contentsOf: separate.url) == data)
            let wrongOwner = try InferenceRequest.freeze(id: UUID(), model: installed, input: .declared(invocation))
            await #expect(throws: InferenceFailure.self) { try await host.estimate(wrongOwner) }
        }
        try record.write(to: target, options: .withoutOverwriting)
    }
}
