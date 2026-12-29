@testable import DAdapterDiffusionAudioEngine
import DInference
import Foundation
import Testing
@testable import DMLXBackend

@Suite struct DiffusionParameterProbe {
    @Test func conditions() throws {
        let directory = FileManager.default.temporaryDirectory
        let source = AudioSourceReference(url: directory.appendingPathComponent("clip.wav"),
            sha256: String(repeating: "b", count: 64), frameCount: 44100, sampleRate: 44100, channels: 2)
        let model = ModelReference(directory: directory, revision: AudioBackendConfiguration.registeredModelRevision)
        let cases: [AudioRequest] = [
            .init(operation: .generate, prompt: "bossa nova", durationSeconds: 1, seed: 41, steps: 8),
            .init(operation: .generate, prompt: "staccato", durationSeconds: 2.5, seed: 0, steps: 50,
                  guidanceScale: 1.25, loadingStrategy: .ssdLayered),
            .init(operation: .variation, prompt: "marimba", durationSeconds: 1, seed: 33, steps: 25,
                  guidanceScale: 1.5, strength: 0.3, source: source, loadingStrategy: .resident),
            .init(operation: .inpaint, prompt: "木管", durationSeconds: 1, seed: 32, steps: 4,
                  strength: 0.75, source: source, editRegion: .init(startFrame: 3, endFrame: 1400))
        ]
        var result = Data()
        for item in cases {
            let catalog = try MLXAudioBackend.catalog(id: DiffusionAudioEngine.descriptor.id, mode: .subprocess)
            let declaration = try #require(catalog.1.first(where: { $0.engine.config["profile"] == .string("sm-music") }))
            let call = try DiffusionAudioEngine.invocation(item, declaration, directory)
            let audio = try DiffusionAudioEngine.audio(call)
            #expect(audio == item)
            try audio.validate()
            let request = InferenceRequest(id: UUID(uuidString: "00000000-0000-4000-8000-000000000011")!,
                                           model: model, input: .audio(audio))
            let data = try DiffusionAudioEngine.encodeRequest(request, audio: audio)
            result.append(data)
            result.append(10)
        }
        if let path = ProcessInfo.processInfo.environment["D_RECORD_DIFFUSION_FROZEN"] {
            try result.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
    }
}

@Suite("Diffusion audio offline check", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["D_TEST_DIFFUSION_ENGINE"] != nil))
struct DiffusionRealTests {
    @Test func fixedAudio() async throws {
        let env = ProcessInfo.processInfo.environment
        func path(_ key: String) throws -> URL { URL(fileURLWithPath: try #require(env[key])) }
        let root = try path("D_TEST_DIFFUSION_ENGINE")
        let output = try path("D_TEST_DIFFUSION_OUTPUT")
        let model = ModelReference(directory: try path("D_TEST_DIFFUSION_MODEL"),
                                   revision: AudioBackendConfiguration.registeredModelRevision)
        let config = try AudioBackendConfiguration(
            pythonExecutable: path("D_TEST_DIFFUSION_PYTHON"),
            providerScript: root.appendingPathComponent("provider/d_audio_backend.py"),
            vendorDirectory: root.appendingPathComponent("vendor"),
            modelManifest: root.appendingPathComponent("model-manifests/sm-music.json"),
            artifactDirectory: output, profile: .smMusic, timeoutSeconds: 1200)
        let backend = try IsolatedDiffusionDriver(configuration: config)
        let audio = AudioRequest(operation: .generate, prompt: "bright short piano arpeggio, no vocals",
                                 durationSeconds: 2, seed: 42, steps: 8, guidanceScale: 1, loadingStrategy: .ssdLayered)
        let request = InferenceRequest(model: model, input: .audio(audio), memoryBudgetBytes: 12 * 1_073_741_824)
        do {
            _ = try await backend.estimates(request)
            let result = try await backend.execute(request) { _ in }
            let file = try #require(result.artifacts.first)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(result).write(to: output.appendingPathComponent("verified-audio.json"),
                                             options: .withoutOverwriting)
            #expect(file.url.lastPathComponent == "output.wav")
            await backend.release()
        } catch {
            await backend.release()
            throw error
        }
    }
}
