@testable import DAdapterMusicEngine
import DInference
import DRuntime
import Foundation
import Testing
@testable import DMLXBackend

@Suite(.serialized)
struct MusicMigrationProbe {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["D_TEST_MUSIC_ENGINE"] != nil))
    func exactRequestAndWAV() async throws {
        let env = ProcessInfo.processInfo.environment
        let target = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_RECORD"]))
        let out = target.deletingPathExtension().appendingPathExtension("outputs")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let root = URL(fileURLWithPath: try #require(env["D_TEST_MUSIC_ENGINE"]), isDirectory: true)
        let model = URL(fileURLWithPath: try #require(env["D_TEST_IMAGE_FILES"]))
            .appendingPathComponent("Magenta-RealTime-2-small/magenta-rt-v2", isDirectory: true)
        let host = try MLXMRT2Backend(configuration: .init(
            pythonExecutable: URL(fileURLWithPath: try #require(env["D_TEST_PYTHON_EXECUTABLE"])),
            providerScript: root.appendingPathComponent("provider/d_audio_mrt2_backend.py"),
            vendorDirectory: root.appendingPathComponent("vendor", isDirectory: true),
            modelManifest: root.appendingPathComponent("model-manifests/mrt2-small.json"), artifactDirectory: out))
        let source = ModelReference(directory: model, revision: MRT2BackendConfiguration.registeredModelRevision)
        let samples = [
            AudioRequest(prompt: "A soft piano chord", seed: 45, noteSequence: .init(durationFrames: 100, notes: nil)),
            AudioRequest(prompt: "A soft piano chord", seed: 42, noteSequence: .init(durationFrames: 1, notes: nil)),
            AudioRequest(prompt: "Silent", seed: 0, noteSequence: .init(durationFrames: 400, notes: [])),
            AudioRequest(prompt: "Piano", seed: 43, noteSequence: .init(durationFrames: 25, notes: [
                .init(pitch: 67, startFrame: 12, endFrame: 20), .init(pitch: 61, startFrame: 0, endFrame: 17)]))
        ]
        var record = Data()
        let id = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000042"))
        for audio in samples {
            let request = InferenceRequest(id: id, model: source, input: .audio(audio))
            guard case .declared(let projection) = try host.projected(request).input else {
                throw InferenceFailure.invalidRequest("Missing declared projection")
            }
            let input = try MusicEngine.audio(projection)
            #expect(input == audio)
            let value = try await host.estimate(request)
            record.append(try MusicEngine.encodeRequest(request, audio: input))
            record.append(Data("\n\(value.peakBytes)\n".utf8))
            await host.release()
        }
        try record.write(to: target, options: .withoutOverwriting)
        let runtime = try InferenceRuntime(backends: [host],
            configuration: .init(memoryBudgetBytes: 12 * 1_073_741_824))
        for (i, sample) in samples.prefix(2).enumerated() {
            let run = try await runtime.submit(InferenceRequest(model: source, input: .audio(sample)),
                                               backendID: host.descriptor.id)
            for try await _ in run.events {}
            guard case .completed(let result) = await run.outcome() else {
                Issue.record("Generation failed: \(await run.outcome())")
                return
            }
            let file = try #require(result.artifacts.first)
            try Data(contentsOf: file.url).write(to: target.appendingPathExtension("run\(i)"), options: .withoutOverwriting)
            let previous = try Data(contentsOf: file.url)
            let owner = UUID()
            let reserved = out.appendingPathComponent((owner.uuidString + "-" + UUID().uuidString).lowercased(), isDirectory: true)
            let installed = ModelReference(directory: model, revision: source.revision, installationID: UUID())
            let declaration = try #require(host.declarations.first { $0.executionRevision == source.revision })
            let call = try declaration.noteInvocation(sample, directory: reserved)
            let current = try InferenceRequest.freeze(id: owner, model: installed, input: .declared(call))
            let next = try await runtime.submit(current, backendID: host.descriptor.id)
            for try await _ in next.events {}
            guard case .completed(let output) = await next.outcome() else {
                Issue.record("Installed generation failed: \(await next.outcome())")
                return
            }
            let wave = try #require(output.artifacts.first)
            #expect(wave.url.standardizedFileURL == reserved.appendingPathComponent("job/output.wav").standardizedFileURL)
            let bytes = try Data(contentsOf: wave.url)
            try bytes.write(to: target.appendingPathExtension("installed\(i)"), options: .withoutOverwriting)
            #expect(bytes == previous)
            let state = await runtime.snapshot()
            #expect(state.reservedBytes == 0 && state.activeRunID == nil)
        }
        await runtime.shutdown()
    }
}
